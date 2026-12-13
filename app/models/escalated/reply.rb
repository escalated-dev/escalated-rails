# frozen_string_literal: true

module Escalated
  class Reply < ApplicationRecord
    self.table_name = Escalated.table_name('replies')

    default_scope { Escalated::TicketAccess.children(self) }

    belongs_to :ticket, class_name: 'Escalated::Ticket'
    belongs_to :author, polymorphic: true, optional: true
    has_many :attachments, as: :attachable, dependent: :destroy, class_name: 'Escalated::Attachment'
    has_many :mentions, class_name: 'Escalated::Mention', dependent: :destroy

    validates :body, presence: true

    scope :public_replies, -> { where(is_internal: false) }
    scope :internal_notes, -> { where(is_internal: true) }
    scope :system_messages, -> { where(is_system: true) }
    scope :pinned, -> { where(is_pinned: true) }
    scope :chronological, -> { order(created_at: :asc) }
    scope :reverse_chronological, -> { order(created_at: :desc) }

    # Set on a public reply a workflow or automation writes with no author, so
    # it is not mistaken for the customer's (agent unread markers).
    attr_accessor :system_authored

    before_create :stamp_source
    after_create :touch_ticket
    after_create :process_mentions
    after_create :record_customer_activity

    def public?
      !is_internal
    end

    def internal?
      is_internal
    end

    def system?
      is_system
    end

    def pinned?
      is_pinned
    end

    private

    # Where the reply came from (metadata.source), set by
    # Escalated::Mcp::ReplySource for replies written through the MCP server.
    def stamp_source
      source = Escalated::Mcp::ReplySource.take
      return unless source && has_attribute?(:metadata)

      self.metadata = (metadata.is_a?(Hash) ? metadata : {}).merge('source' => source)
    end

    def touch_ticket
      ticket.touch
    end

    # A customer-side public reply is unread activity for agents
    # (ADR 2026-11-05-agent-panel-data).
    def record_customer_activity
      Escalated::Services::TicketReads.reply_created(self)
    end

    def process_mentions
      # An imported reply's @mentions were made, and answered, in the old
      # system: notifying for them now would be noise.
      return if Escalated::Support::ImportContext.importing?

      Escalated::MentionService.new.process_mentions(self)
    end
  end
end
