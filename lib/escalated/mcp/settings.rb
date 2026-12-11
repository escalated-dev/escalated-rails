# frozen_string_literal: true

module Escalated
  module Mcp
    # The MCP server's admin settings (Admin > Settings > MCP, docs/mcp.md),
    # read from the settings table with `config.mcp` as the fallback until an
    # admin saves them, then the ESCALATED_MCP_* environment variables. An
    # install that cannot read the settings table gets the fallbacks.
    module Settings
      ENABLED = 'mcp_enabled'
      ALLOW_CUSTOMER_REPLIES = 'mcp_allow_customer_replies'
      ALLOW_TICKET_UPDATES = 'mcp_allow_ticket_updates'
      KEYS = [ENABLED, ALLOW_CUSTOMER_REPLIES, ALLOW_TICKET_UPDATES].freeze

      # The api_tokens.kind of tokens made on the connect page.
      TOKEN_KIND = 'mcp'
      # Prefix of the names of those tokens.
      TOKEN_NAME_PREFIX = 'MCP: '

      TRUE_VALUES = %w[1 true yes on].freeze

      module_function

      def enabled?
        bool(ENABLED, config_value(:enabled) { env_flag('ESCALATED_MCP_ENABLED', false) })
      end

      def allow_customer_replies?
        fallback = config_value(:allow_customer_replies) { env_flag('ESCALATED_MCP_ALLOW_CUSTOMER_REPLIES', false) }
        bool(ALLOW_CUSTOMER_REPLIES, fallback)
      end

      def allow_ticket_updates?
        fallback = config_value(:allow_ticket_updates) { env_flag('ESCALATED_MCP_ALLOW_TICKET_UPDATES', true) }
        bool(ALLOW_TICKET_UPDATES, fallback)
      end

      def all
        {
          ENABLED => enabled?,
          ALLOW_CUSTOMER_REPLIES => allow_customer_replies?,
          ALLOW_TICKET_UPDATES => allow_ticket_updates?
        }
      end

      # Browser origins, besides this app's own, that may call the endpoint.
      def allowed_origins
        Array(config[:allowed_origins]).map(&:to_s)
      end

      # The URL an MCP client connects to: absolute when `config.app_url` is
      # set, else a path the page resolves against the browser's address.
      def endpoint_url(request = nil)
        path = "/#{Escalated.configuration.api_prefix.to_s.delete_prefix('/').delete_suffix('/')}/mcp"
        base = Escalated.configuration.app_url.to_s.sub(%r{/+\z}, '')
        base = request.base_url if base.empty? && request
        "#{base}#{path}"
      end

      def config
        (Escalated.configuration.mcp || {}).to_h.transform_keys(&:to_sym)
      end

      def config_value(name)
        config.key?(name) ? truthy?(config[name]) : yield
      end

      def bool(key, default)
        Escalated::EscalatedSetting.get_bool(key, default: default)
      rescue ActiveRecord::ActiveRecordError
        default # The settings table may not exist yet.
      end

      def env_flag(name, default)
        value = ENV.fetch(name, nil)
        value.nil? || value.strip.empty? ? default : truthy?(value)
      end

      def truthy?(value)
        value == true || TRUE_VALUES.include?(value.to_s.strip.downcase)
      end
    end
  end
end
