# frozen_string_literal: true

module Escalated
  module Ai
    # Any provider that speaks the OpenAI chat completions API: OpenAI,
    # OpenRouter, Groq, Together, Mistral, DeepSeek, Azure OpenAI's v1
    # endpoint, and local servers such as Ollama, LM Studio and vLLM.
    class OpenAiCompatibleDriver < HttpDriver
      def complete(connection, system, user, max_tokens, temperature)
        base = connection.base_url.to_s.chomp('/')
        token_parameter = max_completion_tokens?(connection) ? 'max_completion_tokens' : 'max_tokens'
        send_temperature = !temperature_unsupported?(connection)
        swapped_tokens = false
        response = nil

        # At most one retry for each parameter a model may refuse.
        3.times do
          payload = { 'model' => connection.model, 'messages' => [
            { 'role' => 'system', 'content' => system },
            { 'role' => 'user', 'content' => user }
          ] }
          payload[token_parameter] = max_tokens
          payload['temperature'] = temperature if send_temperature

          response = send_request(connection, :post, "#{base}/chat/completions", payload)
          return parse_completion(response.json, connection) if response.success?

          if send_temperature && refuses_temperature?(response)
            send_temperature = false
            remember_temperature_unsupported(connection)
            next
          end

          break unless !swapped_tokens && response.status == 400 && response.body.include?('max_completion_tokens')

          token_parameter = token_parameter == 'max_tokens' ? 'max_completion_tokens' : 'max_tokens'
          swapped_tokens = true
        end

        raise failure(connection, response)
      end

      def models(connection)
        response = send_request(connection, :get, "#{connection.base_url.to_s.chomp('/')}/models")
        raise failure(connection, response) unless response.success?

        json = response.json.is_a?(Hash) ? response.json : {}
        model_ids(json['data'] || json['models'] || [])
      end

      protected

      def headers(connection)
        headers = {}
        key = connection.api_key.to_s
        unless key.empty?
          headers['Authorization'] = "Bearer #{key}"
          headers['api-key'] = key if host(connection).include?('.openai.azure.com')
        end
        if host(connection) == 'openrouter.ai'
          headers['HTTP-Referer'] = Escalated.configuration.app_url.to_s if Escalated.configuration.app_url.present?
          headers['X-Title'] = Escalated.configuration.app_name.presence || 'Escalated'
        end
        headers
      end

      private

      # OpenAI's own API wants max_completion_tokens; most compatible servers
      # only know max_tokens.
      def max_completion_tokens?(connection)
        host(connection) == 'api.openai.com'
      end

      def parse_completion(json, connection)
        json = {} unless json.is_a?(Hash)
        choice = Array(json['choices']).first || {}
        message = choice['message'].is_a?(Hash) ? choice['message'] : {}
        content = message['content']
        if content.is_a?(Array)
          content = content.filter_map { |part| part['text'] if part.is_a?(Hash) && part['text'].is_a?(String) }.join
        end
        text = content.to_s.strip

        if text.empty?
          refusal = message['refusal']
          if refusal.is_a?(String) && !refusal.strip.empty?
            raise ProviderError,
                  clean(connection, "The model declined: #{refusal}")
          end
          raise ProviderError, TOKEN_LIMIT_MESSAGE if choice['finish_reason'] == 'length'

          raise ProviderError, 'The provider returned an empty answer.'
        end

        usage = json['usage'].is_a?(Hash) ? json['usage'] : {}
        Result.new(
          text: text,
          input_tokens: integer_or_nil(usage['prompt_tokens']),
          output_tokens: integer_or_nil(usage['completion_tokens']),
          model: json['model'].is_a?(String) ? json['model'] : connection.model
        )
      end
    end
  end
end
