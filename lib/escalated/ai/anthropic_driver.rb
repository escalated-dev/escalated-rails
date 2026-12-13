# frozen_string_literal: true

module Escalated
  module Ai
    # Anthropic's Messages API.
    class AnthropicDriver < HttpDriver
      DEFAULT_BASE_URL = 'https://api.anthropic.com'
      VERSION = '2023-06-01'

      def complete(connection, system, user, max_tokens, temperature)
        send_temperature = !temperature_unsupported?(connection)
        response = nil

        2.times do
          payload = {
            'model' => connection.model,
            'max_tokens' => max_tokens,
            'system' => system,
            'messages' => [{ 'role' => 'user', 'content' => user }]
          }
          payload['temperature'] = temperature if send_temperature

          response = send_request(connection, :post, url(connection, 'messages'), payload)
          break unless send_temperature && refuses_temperature?(response)

          send_temperature = false
          remember_temperature_unsupported(connection)
        end

        raise failure(connection, response) unless response.success?

        parse_message(response.json, connection)
      end

      def models(connection)
        response = send_request(connection, :get, "#{url(connection, 'models')}?limit=1000")
        raise failure(connection, response) unless response.success?

        model_ids(response.json.is_a?(Hash) ? response.json['data'] : [])
      end

      protected

      def headers(connection)
        headers = { 'anthropic-version' => VERSION }
        key = connection.api_key.to_s
        headers['x-api-key'] = key unless key.empty?
        headers
      end

      private

      def url(connection, path)
        base = connection.base_url.to_s.strip.chomp('/')
        base = DEFAULT_BASE_URL if base.empty?
        base = "#{base}/v1" unless base.end_with?('/v1')
        "#{base}/#{path}"
      end

      def parse_message(json, connection)
        json = {} unless json.is_a?(Hash)
        text = Array(json['content']).filter_map do |block|
          block['text'] if block.is_a?(Hash) && block['type'] == 'text' && block['text'].is_a?(String)
        end.join.strip

        if text.empty?
          raise ProviderError, 'The model declined to answer this request.' if json['stop_reason'] == 'refusal'
          raise ProviderError, TOKEN_LIMIT_MESSAGE if json['stop_reason'] == 'max_tokens'

          raise ProviderError, 'The provider returned an empty answer.'
        end

        usage = json['usage'].is_a?(Hash) ? json['usage'] : {}
        Result.new(
          text: text,
          input_tokens: integer_or_nil(usage['input_tokens']),
          output_tokens: integer_or_nil(usage['output_tokens']),
          model: json['model'].is_a?(String) ? json['model'] : connection.model
        )
      end
    end
  end
end
