# frozen_string_literal: true

module Escalated
  class InboundEmail < ApplicationRecord
    self.table_name = Escalated.table_name('inbound_emails')

    belongs_to :ticket, class_name: 'Escalated::Ticket', optional: true
    belongs_to :reply, class_name: 'Escalated::Reply', optional: true

    enum :status, {
      pending: 'pending',
      processed: 'processed',
      failed: 'failed',
      spam: 'spam',
      # Refused on purpose, such as an agent's emailed reply that failed a
      # check; the reason code is in error_message.
      rejected: 'rejected',
      # Not acted on, such as an out-of-office reply to an agent address.
      ignored: 'ignored'
    }

    # '' when the message names no single sender.
    validates :from_email, exclusion: { in: [nil], message: :blank }
    validates :to_email, presence: true
    validates :subject, presence: true
    validates :adapter, presence: true
    validates :message_id, uniqueness: true, allow_nil: true

    scope :unprocessed, -> { where(status: :pending) }
    scope :recent, -> { order(created_at: :desc) }

    # Lock the row and tell whether the message still has no outcome: another
    # worker may have taken it over. Call it in the transaction that processes it.
    def lock_unprocessed!
      lock!
      pending? && ticket_id.nil?
    end

    def mark_processed!(ticket:, reply: nil)
      update!(
        status: :processed,
        ticket: ticket,
        reply: reply,
        processed_at: Time.current
      )
    end

    def mark_failed!(error)
      update!(
        status: :failed,
        error_message: error.to_s,
        processed_at: Time.current
      )
    end

    def mark_spam!
      update!(
        status: :spam,
        processed_at: Time.current
      )
    end

    # Record a message that was refused on purpose. The reason code is kept
    # in error_message.
    def mark_rejected!(reason, ticket: nil)
      update!(
        status: :rejected,
        error_message: reason.to_s,
        ticket: ticket || self.ticket,
        processed_at: Time.current
      )
    end

    def mark_ignored!(reason)
      update!(
        status: :ignored,
        error_message: reason.to_s,
        processed_at: Time.current
      )
    end

    def processed?
      status == 'processed'
    end

    def duplicate?
      return false if message_id.blank?

      self.class.where(message_id: message_id)
          .where.not(id: id)
          .exists?
    end
  end
end
