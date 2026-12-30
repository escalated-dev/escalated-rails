# frozen_string_literal: true

module Escalated
  class PollImapJob < ApplicationJob
    queue_as :escalated

    # Poll the configured IMAP mailbox for unread messages and process them
    # as inbound emails.
    #
    # This job should be scheduled periodically (e.g., every 2-5 minutes)
    # via a cron scheduler like `whenever`, `sidekiq-cron`, or `good_job`.
    #
    # Example with sidekiq-cron:
    #   Sidekiq::Cron::Job.create(
    #     name: "Poll IMAP for inbound emails",
    #     cron: "*/5 * * * *",
    #     class: "Escalated::PollImapJob"
    #   )
    #
    # A run takes up to `limit` unread messages, oldest first. Each is marked
    # read once there is a record of the outcome in the inbound emails, a
    # failed one included, so one bad message is not tried forever. After a
    # database error it stays unread and is tried again on the next run.
    def perform(limit: Escalated::Mail::Adapters::ImapAdapter::BATCH_LIMIT)
      unless Escalated.configuration.inbound_email_enabled
        Rails.logger.debug('[Escalated::PollImapJob] Inbound email is disabled, skipping')
        return
      end

      unless Escalated.configuration.inbound_email_adapter.to_s == 'imap'
        Rails.logger.debug('[Escalated::PollImapJob] IMAP adapter not configured, skipping')
        return
      end

      unless imap_configured?
        Rails.logger.warn('[Escalated::PollImapJob] IMAP credentials not configured')
        return
      end

      Rails.logger.info('[Escalated::PollImapJob] Polling IMAP mailbox...')

      processed = 0
      failed = 0

      unread = Escalated::Mail::Adapters::ImapAdapter.new.poll(limit: limit) do |message, error, *ids|
        next :recorded if recorded?(message, ids.last)

        record = process_message(message, error, *ids)
        record&.processed? ? processed += 1 : failed += 1

        # One still pending is offered again later.
        record.present? && (!record.pending? || record.ticket_id.present?)
      end

      Rails.logger.info(
        "[Escalated::PollImapJob] Completed: #{processed} processed, #{failed} failed out of #{unread} unread"
      )

      { total: processed + failed, processed: processed, failed: failed }
    end

    private

    # Whether an earlier run saved the outcome but could not mark it read.
    def recorded?(message, delivery_id)
      ids = [message&.message_id, delivery_id].compact_blank
      ids.any? && InboundEmail.where(message_id: ids).where.not(status: :pending).exists?
    rescue StandardError => e
      Rails.logger.warn("[Escalated::PollImapJob] Could not look up #{delivery_id}: #{e.message}")
      false
    end

    # The record of one message, or nil after a database error, which says
    # nothing about the message.
    def process_message(message, error, mailbox_id, delivery_id)
      raise error if message.nil?

      Services::InboundEmailService.process(message, adapter_name: 'imap', retry_later: true) ||
        raise(ArgumentError, 'The message has no sender or recipient.')
    rescue StandardError => e
      Rails.logger.error("[Escalated::PollImapJob] Failed to process #{mailbox_id}: #{e.message}")
      return if Services::InboundEmailService.database_error?(e)

      record_unreadable(e, message, mailbox_id, delivery_id)
    end

    def record_unreadable(error, message, mailbox_id, delivery_id)
      Services::InboundEmailService.record_unreadable(
        'imap', error, message: message, mailbox_id: mailbox_id, message_id: delivery_id
      )
    rescue StandardError => e
      Rails.logger.error("[Escalated::PollImapJob] Could not record #{mailbox_id}: #{e.message}")
      nil
    end

    def imap_configured?
      config = Escalated.configuration
      config.imap_host.present? &&
        config.imap_username.present? &&
        config.imap_password.present?
    end
  end
end
