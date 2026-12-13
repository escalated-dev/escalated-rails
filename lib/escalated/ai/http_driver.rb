# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'uri'

module Escalated
  module Ai
    # The parts both drivers share: the HTTP call (Net::HTTP, no provider SDK),
    # timeouts, error text and the "this model refuses temperature" memory.
    #
    # Redirects are not followed: a 3xx answer is reported as an error, so a
    # key is never sent on to another host.
    class HttpDriver
      CONNECT_TIMEOUT = 10
      MAX_RESPONSE_BYTES = 8 * 1024 * 1024
      TEMPERATURE_MEMORY = 1.day

      # What came back from the provider: the status, the raw body and the
      # body parsed as JSON (nil when it is not JSON).
      Response = Struct.new(:status, :body, :json) do
        def success?
          status.between?(200, 299)
        end
      end

      # One completion: a system prompt and one user message, no tools.
      def complete(connection, system, user, max_tokens, temperature)
        raise NotImplementedError
      end

      # Model ids the provider lists, sorted.
      def models(connection)
        raise NotImplementedError
      end

      protected

      # Headers sent on every request, including authentication.
      def headers(connection)
        raise NotImplementedError
      end

      def send_request(connection, method, url, body = nil)
        uri = URI.parse(url)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == 'https'
        http.open_timeout = CONNECT_TIMEOUT
        http.read_timeout = Settings.timeout
        http.write_timeout = Settings.timeout

        request = (method == :get ? Net::HTTP::Get : Net::HTTP::Post).new(uri)
        request['Accept'] = 'application/json'
        request['Content-Type'] = 'application/json'
        headers(connection).each { |name, value| request[name] = value }
        request.body = JSON.generate(body) if body

        text = String.new(encoding: Encoding::BINARY)
        response = http.request(request) do |incoming|
          incoming.read_body do |chunk|
            if text.bytesize + chunk.bytesize > MAX_RESPONSE_BYTES
              raise ProviderError, 'The provider response exceeded the size limit.'
            end

            text << chunk
          end
        end
        Response.new(response.code.to_i, text, parse_json(text))
      rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
        raise ProviderError, "The provider did not answer within #{Settings.timeout} seconds."
      rescue URI::InvalidURIError, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError => e
        raise ProviderError, clean(connection, "Could not connect to the provider: #{e.message}")
      rescue ProviderError
        raise
      rescue StandardError => e
        # A malformed answer (Net::HTTPBadResponse, a broken gzip body) or a
        # header Net::HTTP refuses: report it like a connection failure
        # rather than letting it reach the browser as a 500.
        raise ProviderError, clean(connection, "Could not connect to the provider: #{e.class.name.demodulize}")
      end

      # The provider's own error text, or a plain description of the status.
      def error_message(connection, response)
        json = response.json
        first = json.is_a?(Array) && json.first.is_a?(Hash) ? json.first : json

        if first.is_a?(Hash)
          candidates = [
            first.dig('error', 'message'), first['error'], first['message'], first['detail'],
            first['detail'].is_a?(Array) && first['detail'].first.is_a?(Hash) ? first['detail'].first['msg'] : nil
          ]
          text = candidates.find { |candidate| candidate.is_a?(String) && !candidate.strip.empty? }
          return clean(connection, "The provider answered #{response.status}: #{text.strip}") if text
        end

        case response.status
        when 401, 403 then "The provider refused the API key (#{response.status})."
        when 404 then 'The provider answered 404. Check the base URL and the model name.'
        when 429 then 'The provider is rate limiting this key (429). Try again shortly.'
        else "The provider answered #{response.status}."
        end
      end

      # Shorten provider text and make sure the key can never be echoed back.
      def clean(connection, message)
        key = connection.api_key.to_s
        message = message.gsub(key, '[api key]') unless key.empty?
        message.gsub(/\s+/, ' ').truncate(300, omission: '...')
      end

      def failure(connection, response)
        ProviderError.new(error_message(connection, response), status: response.status)
      end

      # Some models refuse a `temperature` (reasoning models, the newest Claude
      # models). After one refusal the connection's model is remembered for a
      # day, so later requests skip the parameter instead of failing first.
      def temperature_unsupported?(connection)
        Rails.cache.read(temperature_cache_key(connection)) ? true : false
      end

      def remember_temperature_unsupported(connection)
        Rails.cache.write(temperature_cache_key(connection), true, expires_in: TEMPERATURE_MEMORY)
      end

      def refuses_temperature?(response)
        response.status == 400 && response.body.downcase.include?('temperature')
      end

      def model_ids(data)
        Array(data).filter_map { |model| model['id'] if model.is_a?(Hash) && model['id'].is_a?(String) }
                   .reject(&:empty?)
                   .uniq
                   .sort_by { |id| natural_key(id) }
      end

      def host(connection)
        URI.parse(connection.base_url.to_s).host.to_s.downcase
      rescue URI::InvalidURIError
        ''
      end

      def integer_or_nil(value)
        value.is_a?(Numeric) || value.to_s.match?(/\A\d+\z/) ? value.to_i : nil
      end

      private

      # Natural, case-insensitive order: gpt-4 before gpt-4o before gpt-10.
      def natural_key(id)
        id.downcase.scan(/\d+|\D+/).map { |part| part.match?(/\A\d/) ? [0, part.to_i, ''] : [1, 0, part] }
      end

      def parse_json(body)
        return nil if body.nil? || body.strip.empty?

        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      def temperature_cache_key(connection)
        "escalated-ai:no-temperature:#{Digest::SHA1.hexdigest([connection.driver, connection.base_url,
                                                               connection.model].join('|'))}"
      end
    end
  end
end
