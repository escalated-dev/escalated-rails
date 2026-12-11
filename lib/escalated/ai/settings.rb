# frozen_string_literal: true

module Escalated
  module Ai
    # AI assist settings (docs/ai-assist.md).
    #
    # Each `ai_<key>` admin setting lives in the settings table
    # (Escalated::EscalatedSetting); until an admin saves one, `config.ai[<key>]`
    # is the fallback, then the default below. Every Escalated backend uses the
    # same setting keys and defaults.
    module Settings
      FEATURES = %w[suggest_reply summarize rewrite].freeze

      # Setting key => [type, default].
      KEYS = {
        'ai_enabled' => [:bool, false],
        'ai_default_connection_id' => [:int_or_null, nil],
        'ai_feature_suggest_reply' => [:bool, true],
        'ai_feature_summarize' => [:bool, true],
        'ai_feature_rewrite' => [:bool, true],
        'ai_instructions' => [:string, ''],
        'ai_include_internal_notes' => [:bool, false],
        'ai_include_customer_email' => [:bool, false],
        'ai_knowledge_base' => [:bool, true],
        'ai_max_output_tokens' => [:int, 800],
        'ai_temperature' => [:float, 0.3],
        'ai_requests_per_minute' => [:int, 10],
        'ai_log_content' => [:bool, false]
      }.freeze

      BOOLEAN_KEYS = KEYS.select { |_, (type, _)| type == :bool }.keys.freeze

      # Config-only values: seconds to wait for the provider, and the most ticket
      # text sent with one request.
      DEFAULT_TIMEOUT = 60
      DEFAULT_MAX_CONTEXT_CHARACTERS = 24_000

      TRUE_VALUES = %w[1 true yes on].freeze

      module_function

      def get(key)
        type, default = KEYS.fetch(key.to_s) { raise ArgumentError, "Unknown AI setting [#{key}]." }

        stored = Escalated::EscalatedSetting.get(key.to_s)
        value = stored.nil? ? config_value(key.to_s.delete_prefix('ai_').to_sym, default) : stored

        cast(type, value)
      end

      # Every setting, typed.
      def all
        KEYS.keys.index_with { |key| get(key) }
      end

      # Stores the given settings; keys that are not AI settings are ignored.
      def save(values)
        values.each do |key, value|
          next unless KEYS.key?(key.to_s)

          stored = case value
                   when true then '1'
                   when false then '0'
                   when nil then ''
                   else value.to_s
                   end
          Escalated::EscalatedSetting.set(key.to_s, stored)
        end
      end

      def enabled?
        get('ai_enabled')
      end

      def feature_enabled?(feature)
        enabled? && FEATURES.include?(feature.to_s) && get("ai_feature_#{feature}")
      end

      # The connection every feature uses: the admin's default when it is
      # active, otherwise (no default chosen) the oldest active connection. A
      # default that was switched off is not replaced by another connection.
      def connection
        id = get('ai_default_connection_id')
        return Escalated::AiConnection.active.find_by(id: id) unless id.nil?

        Escalated::AiConnection.active.order(:id).first
      end

      # The agent ticket page's `ai` prop: nil unless AI assist is on and has a
      # connection to use, so the page shows no AI controls otherwise.
      def page_prop
        return nil unless enabled? && connection

        { enabled: true, features: FEATURES.index_with { |feature| get("ai_feature_#{feature}") } }
      rescue ActiveRecord::StatementInvalid
        nil # The AI tables may not be migrated yet.
      end

      def timeout
        [config_value(:timeout, DEFAULT_TIMEOUT).to_i, 1].max
      end

      def max_context_characters
        [config_value(:max_context_characters, DEFAULT_MAX_CONTEXT_CHARACTERS).to_i, 2000].max
      end

      def config_value(name, default)
        configured = (Escalated.configuration.ai || {}).to_h.transform_keys(&:to_sym)
        return configured[name] if configured.key?(name)

        env = { enabled: 'ESCALATED_AI_ENABLED', timeout: 'ESCALATED_AI_TIMEOUT' }[name]
        value = env && ENV.fetch(env, nil)
        value.nil? || value.strip.empty? ? default : value
      end

      def cast(type, value)
        case type
        when :bool then value == true || TRUE_VALUES.include?(value.to_s.strip.downcase)
        when :int then value.to_i
        when :float then value.to_f
        when :int_or_null then value.nil? || value.to_s.strip.empty? ? nil : value.to_i
        else value.to_s
        end
      end
    end
  end
end
