# frozen_string_literal: true

module Escalated
  class Ticket < ApplicationRecord
    self.table_name = Escalated.table_name('tickets')

    # Carried here rather than as a column default: MySQL forbids a default on a
    # JSON column, so a database default made the engine impossible to install
    # there at all. Every adapter honours this one the same way.
    attribute :metadata, default: -> { {} }

    belongs_to :requester, polymorphic: true, optional: true
    belongs_to :account, polymorphic: true, optional: true
    belongs_to :contact, class_name: 'Escalated::Contact', optional: true
    belongs_to :assignee,
               class_name: Escalated.configuration.user_class,
               optional: true,
               foreign_key: :assigned_to
    belongs_to :department, optional: true
    belongs_to :sla_policy, optional: true
    has_many :replies, dependent: :destroy
    has_many :attachments, as: :attachable, dependent: :destroy, class_name: 'Escalated::Attachment'
    has_many :activities, class_name: 'Escalated::TicketActivity', dependent: :destroy
    has_and_belongs_to_many :tags,
                            join_table: Escalated.table_name('ticket_tags'),
                            class_name: 'Escalated::Tag'
    has_and_belongs_to_many :followers,
                            join_table: Escalated.table_name('ticket_followers'),
                            class_name: Escalated.configuration.user_class,
                            association_foreign_key: :user_id
    has_one :satisfaction_rating, class_name: 'Escalated::SatisfactionRating', dependent: :destroy
    has_many :pinned_notes, -> { where(is_internal: true, is_pinned: true) },
             class_name: 'Escalated::Reply'
    has_many :links_as_parent,
             class_name: 'Escalated::TicketLink',
             foreign_key: :parent_ticket_id,
             dependent: :destroy
    has_many :links_as_child,
             class_name: 'Escalated::TicketLink',
             foreign_key: :child_ticket_id,
             dependent: :destroy
    belongs_to :merged_into, class_name: 'Escalated::Ticket', optional: true
    has_many :side_conversations, class_name: 'Escalated::SideConversation', dependent: :destroy
    has_many :chat_sessions, class_name: 'Escalated::ChatSession', dependent: :destroy
    has_many :ticket_subjects,
             class_name: 'Escalated::TicketSubject',
             dependent: :destroy,
             inverse_of: :ticket

    enum :status, {
      open: 0,
      in_progress: 1,
      waiting_on_customer: 2,
      waiting_on_agent: 3,
      escalated: 4,
      resolved: 5,
      closed: 6,
      reopened: 7
    }

    enum :priority, {
      low: 0,
      medium: 1,
      high: 2,
      urgent: 3,
      critical: 4
    }

    TICKET_TYPES = %w[question problem incident task].freeze

    validates :subject, presence: true, length: { maximum: 255 }
    validates :description, presence: true
    validates :reference, uniqueness: true, allow_nil: true
    validates :ticket_type, inclusion: { in: TICKET_TYPES }, allow_nil: true

    before_validation :resolve_requester_account, on: :create
    before_create :set_reference
    # A new ticket is customer activity: unread for agents until opened
    # (ADR 2026-11-05-agent-panel-data). Imported tickets are not.
    before_create :set_customer_activity
    has_many :ticket_reads, class_name: 'Escalated::TicketRead', dependent: :delete_all
    # A new guest email has not been verified: its proof, grants and any
    # legacy guest token stop working.
    before_update :revoke_guest_access, if: :will_save_change_to_guest_email?
    validate :complete_account_identity

    default_scope { Escalated::TicketAccess.apply(self) }

    # Scopes
    scope :by_open, lambda {
      where(status: %i[open in_progress waiting_on_customer waiting_on_agent escalated reopened])
    }
    scope :unassigned, -> { where(assigned_to: nil) }
    scope :assigned_to, ->(agent_id) { where(assigned_to: agent_id) }
    scope :breached_sla, lambda {
      where(sla_breached: true)
        .or(where('sla_first_response_due_at < ? AND first_response_at IS NULL', Time.current))
        .or(where('sla_resolution_due_at < ? AND resolved_at IS NULL AND status NOT IN (?)', Time.current, [5, 6]))
    }
    scope :search, lambda { |term|
      where(
        "#{table_name}.subject LIKE :term OR " \
        "#{table_name}.description LIKE :term OR " \
        "#{table_name}.reference LIKE :term",
        term: "%#{sanitize_sql_like(term)}%"
      )
    }
    scope :by_priority, ->(priority) { where(priority: priority) }
    scope :by_ticket_type, ->(ticket_type) { where(ticket_type: ticket_type) }
    scope :by_department, ->(department_id) { where(department_id: department_id) }
    scope :created_between, ->(from, to) { where(created_at: from..to) }
    scope :recent, -> { order(created_at: :desc) }
    scope :chat, -> { where(channel: 'chat') }
    # Public replies move the ticket between waiting states without ending the chat.
    LIVE_CHAT_STATUSES = %w[open in_progress waiting_on_customer waiting_on_agent].freeze
    scope :live_chats, -> { chat.where(status: LIVE_CHAT_STATUSES, chat_ended_at: nil) }
    scope :by_channel, ->(channel) { where(channel: channel) }
    scope :snoozed, -> { where.not(snoozed_until: nil).where('snoozed_until > ?', Time.current) }
    scope :not_snoozed, -> { where(snoozed_until: nil).or(where(snoozed_until: ..Time.current)) }
    scope :snooze_expired, -> { where.not(snoozed_until: nil).where(snoozed_until: ..Time.current) }

    def self.generate_reference
      prefix = Escalated::EscalatedSetting.get('ticket_reference_prefix', 'ESC')
      timestamp = Time.current.strftime('%y%m')
      sequence = SecureRandom.alphanumeric(6).upcase
      "#{prefix}-#{timestamp}-#{sequence}"
    end

    def snoozed?
      snoozed_until.present? && snoozed_until > Time.current
    end

    def open?
      %w[open in_progress waiting_on_customer waiting_on_agent escalated reopened].include?(status)
    end

    def sla_first_response_breached?
      return false unless sla_first_response_due_at
      return false if first_response_at

      Time.current > sla_first_response_due_at
    end

    def sla_resolution_breached?
      return false unless sla_resolution_due_at
      return false if resolved_at

      Time.current > sla_resolution_due_at
    end

    def sla_first_response_warning?
      return false unless sla_first_response_due_at
      return false if first_response_at

      warning_threshold = sla_first_response_due_at - 1.hour
      Time.current > warning_threshold && Time.current <= sla_first_response_due_at
    end

    def sla_resolution_warning?
      return false unless sla_resolution_due_at
      return false if resolved_at

      warning_threshold = sla_resolution_due_at - 2.hours
      Time.current > warning_threshold && Time.current <= sla_resolution_due_at
    end

    def time_to_first_response
      return nil unless first_response_at

      first_response_at - created_at
    end

    def time_to_resolution
      return nil unless resolved_at

      resolved_at - created_at
    end

    # Chat helpers

    def chat?
      channel == 'chat'
    end

    def active_chat_session
      chat_sessions.active.first
    end

    # Guest ticket helpers

    def guest?
      requester_type.nil? && (guest_token.present? || guest_email.present?)
    end

    def requester_name
      return guest_name || 'Guest' if guest?

      if requester
        requester.respond_to?(:name) ? requester.name : requester.to_s
      else
        'Unknown'
      end
    end

    def requester_email
      return guest_email || '' if guest?

      requester.respond_to?(:email) ? requester.email : ''
    end

    # The latest public reply: internal notes are never previewed in a list.
    def latest_public_reply
      replies.public_replies.order(created_at: :desc, id: :desc).first
    end

    def last_reply_at
      replies.public_replies.maximum(:created_at)
    end

    def last_reply_author
      latest = latest_public_reply
      return nil unless latest

      if latest.author
        latest.author.respond_to?(:name) ? latest.author.name : latest.author.email
      else
        guest? ? (guest_name || 'Guest') : 'System'
      end
    end

    def is_live_chat
      chat? && chat_ended_at.nil? && LIVE_CHAT_STATUSES.include?(status)
    end

    def is_snoozed
      snoozed?
    end

    # Follower helpers

    def followed_by?(user_id)
      followers.exists?(id: user_id)
    end

    def follow(user_id)
      user = Escalated.configuration.user_model.find(user_id)
      followers << user unless followed_by?(user_id)
    end

    def unfollow(user_id)
      followers.delete(Escalated.configuration.user_model.find(user_id))
    end

    # Attach a host model as a subject of this ticket (idempotent on ticket+type+id).
    # Rejects types outside the configured allowlist when one is set.
    def attach_subject(subject, role: nil, position: nil)
      type = subject.class.polymorphic_name

      if Escalated::TicketSubjectTypes.allowlist_enforced? &&
         Escalated::TicketSubjectTypes.allowed_type_names.exclude?(type)
        raise ArgumentError, "Subject type [#{type}] is not an allowed ticket subject."
      end

      link = ticket_subjects.find_or_initialize_by(
        subject_type: type,
        subject_id: subject.id.to_s
      )
      link.role = role unless role.nil?
      if position
        link.position = position
      elsif link.new_record?
        link.position = (ticket_subjects.maximum(:position) || -1) + 1
      end
      link.save!
      account = TicketAccess.resolve_account(subject)
      if account
        TicketAccess.with_actor(nil) do
          self.class.where(id: id, account_type: nil, account_id: nil).update_all(
            account_type: account.class.polymorphic_name, account_id: account.id.to_s
          )
          stored = self.class.find(id)
          self.account_type = stored.account_type
          self.account_id = stored.account_id
          # Stored already: an unsaved change would keep the ticket from being locked.
          clear_attribute_changes(%w[account_type account_id])
          association(:account).reset
        end
      end
      link
    end

    def detach_subject(subject)
      ticket_subjects.where(
        subject_type: subject.class.polymorphic_name,
        subject_id: subject.id.to_s
      ).delete_all
    end

    # Replace subjects with the given host models, preserving order.
    # Accepts models or [model, role] pairs.
    def sync_subjects(subjects)
      ticket_subjects.delete_all

      Array(subjects).each_with_index do |entry, index|
        subject, role = entry.is_a?(Array) ? entry : [entry, nil]
        attach_subject(subject, role: role, position: index)
      end
    end

    private

    def revoke_guest_access
      self.guest_access_hash = nil
      self.guest_access_expires_at = nil
      self.guest_verified_email = nil
      self.guest_email_verified_at = nil
      self.guest_token = nil
    end

    def resolve_requester_account
      return unless TicketAccess.accounts[:enabled]
      return if account_type.present? || account_id.present?

      self.account = TicketAccess.resolve_account(requester)
    end

    def complete_account_identity
      return if account_type.nil? == account_id.nil?

      errors.add(:account, 'requires both account_type and account_id')
    end

    def set_customer_activity
      return if Escalated::Support::ImportContext.importing?
      return unless has_attribute?(:last_customer_activity_at)

      self.last_customer_activity_at ||= Time.current
    end

    def set_reference
      self.reference ||= self.class.generate_reference
    end
  end
end
