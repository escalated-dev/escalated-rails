# frozen_string_literal: true

require 'uri'

module Escalated
  module Admin
    # Admin > Settings > AI assist (docs/ai-assist.md): the settings, the
    # provider connections, "Test connection", "Fetch models" and the usage log.
    #
    # API keys go in and never come out: the page sees `api_key_set` only, and
    # a blank (or masked) key on edit keeps the stored one.
    class AiAssistSettingsController < Escalated::ApplicationController
      include Escalated::InertiaForms

      before_action :require_admin!

      USAGE_LIMIT = 100
      KEY_AGAIN = 'Enter the API key again when you change the server it is sent to.'
      TEST_SYSTEM = 'You are checking that an API connection works. Answer with the single word OK.'

      # A setting that failed validation: field => message.
      class Invalid < StandardError
        attr_reader :errors

        def initialize(errors)
          @errors = errors
          super(errors.values.first)
        end
      end

      rescue_from Invalid do |error|
        if json_endpoint?
          render json: { message: error.message, errors: error.errors }, status: :unprocessable_content
        else
          redirect_back_with_form_errors(error.errors, escalated.admin_settings_ai_path)
        end
      end

      def index
        render_page 'Escalated/Admin/Settings/AiAssist', {
          settings: Escalated::Ai::Settings.all,
          connections: Escalated::AiConnection.order(:id).map(&:to_admin_hash),
          drivers: Escalated::AiConnection::DRIVERS,
          usage: usage_rows
        }
      end

      def update
        values = validated_settings
        if values.key?('ai_default_connection_id') && !values['ai_default_connection_id'].nil? &&
           !Escalated::AiConnection.exists?(values['ai_default_connection_id'])
          raise Invalid, { 'ai_default_connection_id' => 'Choose one of the connections below.' }
        end
        if values['ai_enabled'] && !Escalated::AiConnection.active.exists?
          raise Invalid, { 'ai_enabled' => 'Add an active connection before turning AI assist on.' }
        end

        Escalated::Ai::Settings.save(values)
        redirect_back_or_to escalated.admin_settings_ai_path, flash: { success: 'AI assist settings updated.' }
      end

      def store_connection
        connection = Escalated::AiConnection.new(validated_connection)
        connection.api_key = key_from_request.presence
        connection.save!

        redirect_back_or_to escalated.admin_settings_ai_path, flash: { success: 'Connection added.' }
      end

      def update_connection
        connection = Escalated::AiConnection.find(params[:id])
        saved_base_url = connection.base_url
        connection.assign_attributes(validated_connection)

        if boolean_param(params[:clear_api_key])
          connection.api_key = nil
        elsif (key = key_from_request).present?
          connection.api_key = key
        elsif connection.api_key? && moves_key?(saved_base_url, connection.base_url)
          raise Invalid, { 'api_key' => KEY_AGAIN }
        end
        connection.save!

        redirect_back_or_to escalated.admin_settings_ai_path, flash: { success: 'Connection updated.' }
      end

      def destroy_connection
        connection = Escalated::AiConnection.find(params[:id])
        if Escalated::Ai::Settings.get('ai_default_connection_id') == connection.id
          Escalated::Ai::Settings.save('ai_default_connection_id' => nil)
        end
        connection.destroy!

        redirect_back_or_to escalated.admin_settings_ai_path, flash: { success: 'Connection deleted.' }
      end

      # Send a one-line prompt. Takes a saved connection (`connection_id`), the
      # form's unsaved fields, or both (a blank key then uses the saved one).
      # Not written to the usage log.
      def test
        connection = connection_from_request(require_model: true)
        return if performed?

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        max_tokens = Escalated::Ai::Settings.get('ai_max_output_tokens').clamp(16, 200)
        result = Escalated::Ai::Assist.driver_for(connection).complete(
          connection, TEST_SYSTEM, 'Reply with OK.', max_tokens, Escalated::Ai::Settings.get('ai_temperature')
        )
        elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).to_i

        render json: { ok: true, message: "Connected. The model answered in #{elapsed} ms.",
                       model: result.model.presence || connection.model }
      rescue Escalated::Ai::ProviderError => e
        render json: { ok: false, message: e.message }
      end

      # GET {base}/models, for the "Fetch models" button.
      def models
        connection = connection_from_request(require_model: false)
        return if performed?

        render json: { models: Escalated::Ai::Assist.driver_for(connection).models(connection) }
      rescue Escalated::Ai::ProviderError => e
        render json: { message: e.message }, status: :unprocessable_content
      end

      def usage
        render json: { data: usage_rows }
      end

      private

      def json_endpoint?
        %w[test models usage].include?(action_name)
      end

      # The last 100 requests, newest first. Never the prompt or response text.
      def usage_rows
        rows = Escalated::AiRequest.includes(:ai_connection).order(id: :desc).limit(USAGE_LIMIT).to_a
        ids = rows.filter_map(&:user_id).uniq
        users = ids.empty? ? {} : user_class.where(id: ids).index_by { |user| user.id.to_s }

        rows.map do |row|
          {
            id: row.id,
            created_at: row.created_at&.iso8601,
            agent: row.user_id.nil? ? nil : usage_agent_name(users[row.user_id.to_s], row.user_id),
            feature: row.feature,
            connection: row.ai_connection&.name,
            model: row.model,
            input_tokens: row.input_tokens,
            output_tokens: row.output_tokens,
            duration_ms: row.duration_ms,
            status: row.status,
            error: row.error
          }
        end
      rescue ActiveRecord::StatementInvalid
        [] # The AI tables are not migrated yet.
      end

      def usage_agent_name(user, id)
        name = user ? Escalated::Ai::TicketContext.display_name(user, '') : ''
        name.empty? ? "##{id}" : name
      end

      def user_class
        Escalated.configuration.user_class.constantize
      end

      def validated_settings
        input = request.request_parameters
        values = {}
        errors = {}

        Escalated::Ai::Settings::BOOLEAN_KEYS.each do |key|
          next unless input.key?(key)

          boolean = strict_boolean(input[key])
          boolean.nil? ? errors[key] = 'This field must be true or false.' : values[key] = boolean
        end

        if input.key?('ai_default_connection_id')
          raw = input['ai_default_connection_id']
          if raw.nil? || raw.to_s.strip.empty?
            values['ai_default_connection_id'] = nil
          elsif (id = whole_number(raw))
            values['ai_default_connection_id'] = id
          else
            errors['ai_default_connection_id'] = 'Choose one of the connections below.'
          end
        end

        if input.key?('ai_instructions')
          instructions = input['ai_instructions']
          if !instructions.nil? && !instructions.is_a?(String)
            errors['ai_instructions'] = 'The instructions must be text.'
          elsif instructions.to_s.length > 5000
            errors['ai_instructions'] = 'The instructions may not be longer than 5000 characters.'
          else
            values['ai_instructions'] = instructions.to_s
          end
        end

        number_setting(input, values, errors, 'ai_max_output_tokens', 50..32_000, integer: true)
        number_setting(input, values, errors, 'ai_temperature', 0..2, integer: false)
        number_setting(input, values, errors, 'ai_requests_per_minute', 1..600, integer: true)

        raise Invalid, errors if errors.any?

        values
      end

      def number_setting(input, values, errors, key, range, integer:)
        return unless input.key?(key)

        number = integer ? whole_number(input[key]) : decimal(input[key])
        if number.nil? || !range.cover?(number)
          errors[key] = "This must be a #{integer ? 'whole number' : 'number'} from #{range.min} to #{range.max}."
        else
          values[key] = number
        end
      end

      def validated_connection
        input = request.request_parameters
        errors = {}

        name = input['name'].is_a?(String) ? input['name'].strip : ''
        errors['name'] = 'The name is required.' if name.empty?
        errors['name'] = 'The name may not be longer than 100 characters.' if name.length > 100

        driver = input['driver'].to_s
        errors['driver'] = 'Choose a driver.' unless Escalated::AiConnection::DRIVERS.include?(driver)

        base_url = input['base_url'].is_a?(String) ? input['base_url'].strip : ''
        if base_url.empty?
          errors['base_url'] = 'The base URL is required.'
        elsif base_url.length > 500 || !http_url?(base_url)
          errors['base_url'] = 'Enter an http or https URL.'
        end

        key = input['api_key']
        if key.is_a?(String) && key.length > 2000
          errors['api_key'] =
            'The API key may not be longer than 2000 characters.'
        end

        model = input['model'].is_a?(String) ? input['model'].strip : ''
        errors['model'] = 'The model is required.' if model.empty?
        errors['model'] = 'The model may not be longer than 200 characters.' if model.length > 200

        is_active = true
        if input.key?('is_active')
          is_active = strict_boolean(input['is_active'])
          errors['is_active'] = 'This field must be true or false.' if is_active.nil?
        end

        raise Invalid, errors if errors.any?

        { name: name, driver: driver, base_url: base_url.sub(%r{/+\z}, ''), model: model, is_active: is_active }
      end

      def connection_from_request(require_model:)
        input = request.request_parameters.presence || params.to_unsafe_h
        saved_id = check_errors(input, require_model)

        saved = saved_id ? Escalated::AiConnection.find(saved_id) : nil
        connection = saved ? saved.dup : Escalated::AiConnection.new
        %w[driver base_url model].each do |field|
          value = input[field].to_s.strip
          next if value.empty?

          connection[field] = field == 'base_url' ? value.sub(%r{/+\z}, '') : value
        end

        if (key = key_from_request(input)).present?
          connection.api_key = key
        elsif saved&.api_key? && moves_key?(saved.base_url, connection.base_url)
          return render json: { message: KEY_AGAIN }, status: :unprocessable_content
        end
        if require_model && connection.model.to_s.strip.empty?
          return render json: { message: 'Enter a model first.' }, status: :unprocessable_content
        end

        connection
      end

      # Validates Test connection and Fetch models input; returns the saved
      # connection's id, or nil when the form's fields stand alone.
      def check_errors(input, require_model)
        errors = {}
        given = !input['connection_id'].to_s.strip.empty?
        saved_id = given ? whole_number(input['connection_id']) : nil
        errors['connection_id'] = 'Choose a saved connection.' if given && saved_id.nil?

        driver = input['driver'].to_s.strip
        base_url = input['base_url'].to_s.strip
        model = input['model'].to_s.strip
        if saved_id.nil?
          errors['base_url'] = 'The base URL is required.' if base_url.empty?
          errors['model'] = 'Enter a model first.' if require_model && model.empty?
        end
        if (saved_id.nil? || !driver.empty?) && Escalated::AiConnection::DRIVERS.exclude?(driver)
          errors['driver'] = 'Choose a driver.'
        end
        errors['base_url'] = 'Enter an http or https URL.' unless base_url.empty? || valid_base_url?(base_url)
        errors['model'] = 'The model may not be longer than 200 characters.' if model.length > 200
        if input['api_key'].is_a?(String) && input['api_key'].length > 2000
          errors['api_key'] = 'The API key may not be longer than 2000 characters.'
        end
        raise Invalid, errors if errors.any?

        saved_id
      end

      def valid_base_url?(url)
        url.length <= 500 && http_url?(url)
      end

      # The key the admin typed, or '' for "keep the stored key".
      def key_from_request(input = request.request_parameters)
        key = input['api_key'].to_s.strip
        Escalated::Support::SecretMask.masked?(key) ? '' : key
      end

      # Whether a saved key would go to a different server than it was saved
      # for. A key is never sent to a new host unless the admin types it
      # again, so an admin who cannot read the key cannot redirect it.
      def moves_key?(from, to)
        origin(from) != origin(to)
      end

      def origin(url)
        uri = URI.parse(url.to_s)
        "#{uri.scheme}://#{uri.host}:#{uri.port}".downcase
      rescue URI::InvalidURIError
        url.to_s.downcase
      end

      def http_url?(url)
        uri = URI.parse(url)
        %w[http https].include?(uri.scheme&.downcase) && uri.host.present?
      rescue URI::InvalidURIError
        false
      end

      def strict_boolean(value)
        return value if [true, false].include?(value)
        return true if [1, '1', 'true', 'on'].include?(value)
        return false if [0, '0', 'false', 'off', ''].include?(value)

        nil
      end

      def whole_number(value)
        return value if value.is_a?(Integer)

        Integer(value.to_s.strip, 10)
      rescue ArgumentError, TypeError
        nil
      end

      def decimal(value)
        return value.to_f if value.is_a?(Numeric)

        Float(value.to_s.strip)
      rescue ArgumentError, TypeError
        nil
      end
    end
  end
end
