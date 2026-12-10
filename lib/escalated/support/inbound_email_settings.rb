# frozen_string_literal: true

module Escalated
  module Support
    # Inbound email options an admin can change on the Settings page.
    #
    # Each one reads the stored setting (Escalated::EscalatedSetting) first
    # and falls back to Escalated.configuration, so a host that never opens
    # the Settings page keeps whatever its config says.
    #
    #   Setting key                           Config (Escalated.configuration.)
    #   agent_replies_enabled                 agent_replies[:enabled]
    #   agent_replies_require_authentication  agent_replies[:require_authentication]
    #   agent_replies_allowed_domains         agent_replies[:allowed_domains]
    #   agent_replies_notify_on_rejection     agent_replies[:notify_on_rejection]
    #   agent_replies_trusted_authserv_ids    agent_replies[:trusted_authserv_ids]
    #   reopen_on_requester_reply             reopen_on_reply[:requester]
    #   reopen_on_agent_reply                 reopen_on_reply[:agent]
    #   strip_quoted_requester_replies        strip_quoted_requester_replies
    module InboundEmailSettings
      # Reopen a resolved or closed ticket.
      REOPEN_ALWAYS = 'always'
      # Reopen a resolved ticket; leave a closed one closed.
      REOPEN_RESOLVED_ONLY = 'resolved_only'
      # Never change the status.
      REOPEN_NEVER = 'never'
      REOPEN_MODES = [REOPEN_ALWAYS, REOPEN_RESOLVED_ONLY, REOPEN_NEVER].freeze

      # Defaults when neither a setting nor config gives a valid value.
      REOPEN_DEFAULTS = { requester: REOPEN_ALWAYS, agent: REOPEN_NEVER }.freeze

      # Agent reply by email, which also needs config.email_inbound_secret.
      AGENT_REPLY_KEYS = %w[agent_replies_enabled agent_replies_require_authentication
                            agent_replies_allowed_domains agent_replies_notify_on_rejection
                            agent_replies_trusted_authserv_ids].freeze
      REPLY_HANDLING_KEYS = %w[reopen_on_requester_reply reopen_on_agent_reply
                               strip_quoted_requester_replies].freeze
      KEYS = (AGENT_REPLY_KEYS + REPLY_HANDLING_KEYS).freeze

      TRUE_VALUES = %w[1 true yes on].freeze

      module_function

      def agent_replies_enabled?
        bool('agent_replies_enabled', config[:enabled], default: false)
      end

      def agent_replies_require_authentication?
        bool('agent_replies_require_authentication', config[:require_authentication], default: true)
      end

      def agent_replies_notify_on_rejection?
        bool('agent_replies_notify_on_rejection', config[:notify_on_rejection], default: true)
      end

      # Sender domains allowed to post agent replies, lower-cased. Empty means
      # any domain. Stored as text separated by commas, spaces or new lines;
      # config gives an array (a string is accepted too).
      def agent_replies_allowed_domains
        stored = Escalated::EscalatedSetting.get('agent_replies_allowed_domains')
        parse_list(stored.nil? ? config[:allowed_domains] : stored)
      end

      # Authentication-Results authserv-ids to trust, lower-cased: the names
      # your own receiving mail server writes. Empty means no header is
      # trusted, so agent replies through Postmark, Mailgun or IMAP cannot pass
      # sender authentication. SES verdicts do not need it.
      def trusted_authserv_ids
        stored = Escalated::EscalatedSetting.get('agent_replies_trusted_authserv_ids')
        parse_list(stored.nil? ? config[:trusted_authserv_ids] : stored)
      end

      # How an emailed reply changes a resolved or closed ticket, for
      # :requester or :agent replies: 'always', 'resolved_only' or 'never'.
      def reopen_on_reply(kind)
        kind = kind.to_sym
        default = REOPEN_DEFAULTS.fetch(kind, REOPEN_NEVER)
        configured = Escalated.configuration.reopen_on_reply_settings[kind].to_s
        configured = default unless REOPEN_MODES.include?(configured)

        stored = Escalated::EscalatedSetting.get("reopen_on_#{kind}_reply").to_s
        REOPEN_MODES.include?(stored) ? stored : configured
      end

      # Whether quoted history is cut from a requester's emailed reply. An
      # agent's emailed reply is always cut.
      def strip_quoted_requester_replies?
        bool('strip_quoted_requester_replies', Escalated.configuration.strip_quoted_requester_replies, default: false)
      end

      # Whether notifications carry the "reply above this line" marker. Only
      # when something cuts at it, so mail is unchanged for installs that use
      # neither option.
      def reply_marker_enabled?
        agent_replies_enabled? || strip_quoted_requester_replies?
      end

      # Whether agent reply addresses can be issued and checked: the option
      # is on and an inbound secret signs the addresses.
      def agent_reply_addresses?
        !Escalated.configuration.email_inbound_secret.to_s.empty? && agent_replies_enabled?
      end

      def parse_list(value)
        items = value.is_a?(Array) ? value : value.to_s.split(/[\s,;]+/)
        items.map { |item| item.to_s.downcase.gsub(/\A[\s@.]+|[\s@.]+\z/, '') }.reject(&:empty?).uniq
      end

      def config
        Escalated.configuration.agent_replies_settings
      end

      def bool(key, configured, default:)
        stored = Escalated::EscalatedSetting.get(key)
        return TRUE_VALUES.include?(stored.to_s.strip.downcase) unless stored.nil?
        return default if configured.nil?
        return configured if [true, false].include?(configured)

        TRUE_VALUES.include?(configured.to_s.strip.downcase)
      end
    end
  end
end
