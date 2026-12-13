# frozen_string_literal: true

module Escalated
  module Admin
    class SettingsController < Escalated::ApplicationController
      before_action :require_admin!

      SENSITIVE_KEYS = %w[mailgun_signing_key postmark_inbound_token imap_password].freeze
      SSO_SECRET_KEYS = Escalated::Services::SsoService::SECRET_KEYS

      def index
        settings = Escalated::EscalatedSetting.all_as_hash
        SENSITIVE_KEYS.each do |key|
          settings[key] = Escalated::Support::SecretMask.mask(settings[key]) if settings.key?(key)
        end
        settings.merge!(reply_by_email_settings)

        render_page 'Escalated/Admin/Settings', {
          settings: settings,
          # The keys this controller saves. The page shows and posts only
          # these, so the reply-by-email options appear only where they work.
          supported_settings: supported_settings,
          # Why the agent reply switches are missing, or nil.
          agent_replies_notice: agent_replies_notice,
          # Whether the recurring jobs run (Escalated::SchedulerHealth).
          scheduler: Escalated::SchedulerHealth.status_with_warning,
          # Settings that have a page of their own, linked from this one.
          setting_pages: setting_pages
        }
      end

      # Admin > Settings > SSO (ADR 2026-10-29-configurable-access-features):
      # 404 while SSO is switched off. Stored secrets reach the page only as a
      # mask ('' when unset); the page also lists the endpoints for the IdP.
      def sso
        return head(:not_found) unless Escalated::Support::AccessFeatures.sso?

        settings = sso_service.get_config
        SSO_SECRET_KEYS.each { |key| settings[key] = Escalated::Support::SecretMask.mask(settings[key]) }

        render_page 'Escalated/Admin/Settings/SsoSettings', {
          settings: settings,
          endpoints: sso_service.endpoints(escalated)
        }
      end

      def update_sso
        return head(:not_found) unless Escalated::Support::AccessFeatures.sso?

        data = params.permit(*Escalated::Services::SsoService::CONFIG_KEYS).to_h
        errors = sso_errors(data)
        if errors.any?
          return redirect_to(escalated.admin_settings_sso_path, alert: errors.values.first,
                                                                inertia: { errors: errors })
        end

        # The page posts the mask back for a secret the admin did not change.
        SSO_SECRET_KEYS.each { |key| data.delete(key) if Escalated::Support::SecretMask.masked?(data[key]) }
        sso_service.save_config(data)

        redirect_to escalated.admin_settings_sso_path, notice: I18n.t('escalated.admin.settings.updated')
      end

      def update
        # Validated before anything is saved, so a bad entry changes nothing.
        errors = reply_by_email_errors
        origins_error = widget_allowed_origins_error
        errors[:widget_allowed_origins] = origins_error if origins_error
        if errors.any?
          return redirect_to(escalated.admin_settings_path, alert: errors.values.first, inertia: { errors: errors })
        end

        update_widget_settings

        # Boolean settings, each written only when the form sends it: a page
        # that posts one switch (Admin/Settings/TwoFactor's "require for all
        # staff") must not turn the others off.
        boolean_settings.each do |key|
          next unless params.key?(key)

          value = params[key].to_s.in?(%w[1 true on]) ? '1' : '0'
          Escalated::EscalatedSetting.set(key, value)
        end

        # Only written when the form sends it, so an older settings form that
        # has no Live Chat switch does not turn chat off.
        if params.key?(:chat_enabled)
          Escalated::EscalatedSetting.set('chat_enabled', params[:chat_enabled].in?(%w[1 true on]) ? '1' : '0')
        end

        # Integer settings
        %w[auto_close_resolved_after_days max_attachments_per_reply max_attachment_size_kb].each do |key|
          raw = params[key]
          next if raw.blank?

          int_val = raw.to_i
          Escalated::EscalatedSetting.set(key, [0, int_val].max.to_s) if int_val >= 0
        end

        # String settings
        prefix = params[:ticket_reference_prefix].to_s.strip
        if prefix.present? && prefix.match?(/\A[a-zA-Z0-9]+\z/) && prefix.length <= 10
          Escalated::EscalatedSetting.set('ticket_reference_prefix', prefix)
        end

        # Inbound email settings
        update_inbound_email_settings
        update_reply_by_email_settings

        redirect_to escalated.admin_settings_path, notice: I18n.t('escalated.admin.settings.updated')
      end

      private

      # Settings pages of their own, linked from the main settings page:
      # { key, label, description, url }.
      def setting_pages
        [{
          key: 'mcp',
          label: 'MCP server',
          description: 'Let agents connect AI assistants such as Claude, Cursor or VS Code to work tickets as ' \
                       'themselves.',
          url: escalated.admin_settings_mcp_path
        }]
      end

      BOOLEAN_SETTINGS = %w[guest_tickets_enabled allow_customer_close inbound_email_enabled show_powered_by
                            knowledge_base_enabled knowledge_base_public knowledge_base_feedback_enabled].freeze

      # Every other key update saves from this page, for supported_settings.
      PAGE_SETTINGS = (BOOLEAN_SETTINGS + %w[
        chat_enabled auto_close_resolved_after_days max_attachments_per_reply max_attachment_size_kb
        ticket_reference_prefix widget_allowed_origins widget_enabled widget_color widget_position widget_greeting
        inbound_email_adapter inbound_email_address mailgun_signing_key postmark_inbound_token ses_region
        ses_topic_arn imap_host imap_port imap_encryption imap_username imap_password imap_mailbox
      ]).freeze

      REPLY_SETTINGS = Escalated::Support::InboundEmailSettings
      REPLY_BOOLEAN_SETTINGS = %w[agent_replies_enabled agent_replies_require_authentication
                                  agent_replies_notify_on_rejection strip_quoted_requester_replies].freeze
      REPLY_LIST_SETTINGS = %w[agent_replies_allowed_domains agent_replies_trusted_authserv_ids].freeze
      DOMAIN_NAME = /\A(?=.{1,253}\z)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}\z/
      MAIL_SERVER_NAME = /\A[a-z0-9](?:[a-z0-9._-]{0,251}[a-z0-9])?\z/

      # The agent reply switches need config.email_inbound_secret, which
      # signs the reply addresses. Without one they are left off the page.
      def supported_settings
        keys = PAGE_SETTINGS + REPLY_SETTINGS::KEYS
        keys -= REPLY_SETTINGS::AGENT_REPLY_KEYS if agent_replies_notice
        keys
      end

      def agent_replies_notice
        return nil unless Escalated.configuration.email_inbound_secret.to_s.strip.empty?

        'Agent replies by email need a signing secret. Set config.email_inbound_secret ' \
          '(ESCALATED_EMAIL_INBOUND_SECRET) in the Escalated initializer to turn them on here.'
      end

      # The reply-by-email options with the value in effect: a saved setting,
      # else config.
      def reply_by_email_settings
        {
          'agent_replies_enabled' => REPLY_SETTINGS.agent_replies_enabled?,
          'agent_replies_require_authentication' => REPLY_SETTINGS.agent_replies_require_authentication?,
          'agent_replies_allowed_domains' => REPLY_SETTINGS.agent_replies_allowed_domains.join(', '),
          'agent_replies_notify_on_rejection' => REPLY_SETTINGS.agent_replies_notify_on_rejection?,
          'agent_replies_trusted_authserv_ids' => REPLY_SETTINGS.trusted_authserv_ids.join(', '),
          'reopen_on_requester_reply' => REPLY_SETTINGS.reopen_on_reply(:requester),
          'reopen_on_agent_reply' => REPLY_SETTINGS.reopen_on_reply(:agent),
          'strip_quoted_requester_replies' => REPLY_SETTINGS.strip_quoted_requester_replies?
        }
      end

      def reply_by_email_errors
        errors = {}
        %w[reopen_on_requester_reply reopen_on_agent_reply].each do |key|
          next if !params.key?(key) || REPLY_SETTINGS::REOPEN_MODES.include?(params[key].to_s)

          errors[key.to_sym] = 'Choose always, resolved_only or never.'
        end
        { 'agent_replies_allowed_domains' => [DOMAIN_NAME, 'is not a domain name'],
          'agent_replies_trusted_authserv_ids' => [MAIL_SERVER_NAME, 'is not a mail server name'] }
          .each do |key, (pattern, message)|
          next unless params.key?(key)

          invalid = REPLY_SETTINGS.parse_list(params[key].to_s).grep_v(pattern)
          errors[key.to_sym] = %("#{invalid.first}" #{message}.) if invalid.any?
        end
        errors
      end

      # Each key is saved only when the form sends it. Lists are stored
      # normalised ("a.com, b.com").
      def update_reply_by_email_settings
        REPLY_BOOLEAN_SETTINGS.each do |key|
          next unless params.key?(key)

          Escalated::EscalatedSetting.set(key, params[key].to_s.in?(%w[1 true on]) ? '1' : '0')
        end
        REPLY_LIST_SETTINGS.each do |key|
          next unless params.key?(key)

          Escalated::EscalatedSetting.set(key, REPLY_SETTINGS.parse_list(params[key].to_s).join(', '))
        end
        %w[reopen_on_requester_reply reopen_on_agent_reply].each do |key|
          Escalated::EscalatedSetting.set(key, params[key].to_s) if params.key?(key)
        end
      end

      # two_factor_required only while two-factor is switched on.
      def boolean_settings
        return BOOLEAN_SETTINGS unless Escalated::Support::AccessFeatures.two_factor?

        BOOLEAN_SETTINGS + %w[two_factor_required]
      end

      WIDGET_POSITIONS = %w[bottom-right bottom-left].freeze

      # The entries in widget_allowed_origins that are not bare origins, as a
      # message, or nil when every entry is valid (or the field was not sent).
      def widget_allowed_origins_error
        return nil unless params.key?(:widget_allowed_origins)

        invalid = widget_origin_entries.reject { |entry| Escalated::Support::WidgetOrigins.normalize_pattern(entry) }
        return nil if invalid.empty?

        "Not a site origin (scheme://host[:port]): #{invalid.join(', ')}"
      end

      def widget_origin_entries
        params[:widget_allowed_origins].to_s.split(/[\s,]+/).reject(&:empty?)
      end

      # The Support Widget section of the settings screen. Each key is saved only
      # when the form sends it, so other forms posting here leave it alone.
      def update_widget_settings
        if params.key?(:widget_allowed_origins)
          Escalated::EscalatedSetting.set('widget_allowed_origins', widget_origin_entries.join("\n"))
        end
        if params.key?(:widget_enabled)
          enabled = params[:widget_enabled].to_s.in?(%w[1 true on])
          Escalated::EscalatedSetting.set('widget_enabled', enabled ? '1' : '0')
        end
        color = params[:widget_color].to_s.strip
        Escalated::EscalatedSetting.set('widget_color', color) if color.match?(/\A#\h{3}(\h{3})?\z/)
        position = params[:widget_position].to_s
        Escalated::EscalatedSetting.set('widget_position', position) if WIDGET_POSITIONS.include?(position)
        return unless params.key?(:widget_greeting)

        Escalated::EscalatedSetting.set('widget_greeting', params[:widget_greeting].to_s.strip[0, 255])
      end

      def update_inbound_email_settings
        # Adapter selection (mailgun, postmark, ses, imap)
        adapter = params[:inbound_email_adapter].to_s.strip.downcase
        if adapter.present? && %w[mailgun postmark ses imap].include?(adapter)
          Escalated::EscalatedSetting.set('inbound_email_adapter', adapter)
        end

        # Inbound email address
        address = params[:inbound_email_address].to_s.strip
        if address.present? && address.match?(/\A[^@\s]+@[^@\s]+\z/)
          Escalated::EscalatedSetting.set('inbound_email_address', address)
        elsif params.key?(:inbound_email_address) && address.blank?
          Escalated::EscalatedSetting.set('inbound_email_address', '')
        end

        # Adapter-specific string settings (only save if present, skip masked values)
        %w[
          mailgun_signing_key postmark_inbound_token
          ses_region ses_topic_arn
          imap_host imap_username imap_password imap_mailbox
        ].each do |key|
          next unless params.key?(key)

          raw = params[key].to_s.strip
          next if SENSITIVE_KEYS.include?(key) && Escalated::Support::SecretMask.masked?(raw)

          Escalated::EscalatedSetting.set(key, raw)
        end

        # IMAP port (integer)
        if params[:imap_port].present?
          port = params[:imap_port].to_i
          Escalated::EscalatedSetting.set('imap_port', port.to_s) if port.positive? && port <= 65_535
        end

        # IMAP encryption (ssl, tls, starttls, none)
        encryption = params[:imap_encryption].to_s.strip.downcase
        return unless encryption.present? && %w[ssl tls starttls none].include?(encryption)

        Escalated::EscalatedSetting.set('imap_encryption', encryption)
      end

      SSO_URL_KEYS = %w[sso_url sso_login_url sso_logout_url sso_metadata_url sso_oauth_authorize_url
                        sso_oauth_token_url sso_oauth_userinfo_url].freeze
      SSO_REQUIRED = {
        'saml' => %w[sso_entity_id sso_login_url],
        'jwt' => %w[sso_url sso_jwt_secret],
        'oauth' => %w[sso_oauth_authorize_url sso_oauth_token_url sso_oauth_userinfo_url sso_oauth_client_id]
      }.freeze

      def sso_errors(data)
        errors = {}
        provider = data['sso_provider'].to_s
        errors['sso_provider'] = 'The selected SSO provider is invalid.' unless %w[none saml oauth
                                                                                   jwt].include?(provider)
        SSO_URL_KEYS.each do |key|
          value = data[key].to_s
          next if value.empty?

          errors[key] = 'This must be a valid URL.' unless value.length <= 500 && value.match?(%r{\Ahttps?://\S+\z})
        end
        algorithm = data['sso_jwt_algorithm'].to_s
        if algorithm.present? && Escalated::Services::SsoService::JWT_ALGORITHMS.exclude?(algorithm)
          errors['sso_jwt_algorithm'] = 'The selected algorithm is invalid.'
        end
        SSO_REQUIRED.fetch(provider, []).each do |key|
          present = data[key].present? || (SSO_SECRET_KEYS.include?(key) && sso_service.get_config[key].present?)
          errors[key] ||= 'This field is required.' unless present
        end
        errors
      end

      def sso_service
        @sso_service ||= Escalated::Services::SsoService.new
      end

      def admin_settings_path
        "/#{Escalated.configuration.route_prefix}/admin/settings"
      end
    end
  end
end
