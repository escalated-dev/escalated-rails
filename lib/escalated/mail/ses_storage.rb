# frozen_string_literal: true

require 'net/http'
require 'openssl'

module Escalated
  module Mail
    # One signed, bounded read after the inbound controller has verified SNS.
    class SesStorage
      MAX_BYTES = 40 * 1024 * 1024

      def initialize
        @bucket = ENV.fetch('ESCALATED_SES_S3_BUCKET', nil)
        @region = ENV['ESCALATED_SES_S3_REGION'].presence || Escalated.configuration.ses_region.presence || 'us-east-1'
        @key = ENV['ESCALATED_SES_S3_KEY'].presence || ENV.fetch('AWS_ACCESS_KEY_ID', nil)
        @secret = ENV['ESCALATED_SES_S3_SECRET'].presence || ENV.fetch('AWS_SECRET_ACCESS_KEY', nil)
        @token = ENV['ESCALATED_SES_S3_SESSION_TOKEN'].presence || ENV.fetch('AWS_SESSION_TOKEN', nil)
      end

      def read(action)
        unless @bucket.present? && action['bucketName'] == @bucket
          Rails.logger.warn('[Escalated] Ignoring SES storage outside the configured S3 bucket')
          return
        end

        key = action['objectKey']
        raise 'Missing SES S3 credentials' if @key.blank? || @secret.blank?
        raise 'Missing SES S3 object key' unless key.is_a?(String) && !key.empty?
        raise 'Invalid SES S3 configuration' unless @region.match?(/\A[a-z0-9-]+\z/) &&
                                                    @bucket.match?(/\A[a-z0-9][a-z0-9.-]*[a-z0-9]\z/)

        host = "s3.#{@region}.amazonaws.com"
        encoded = key.b.gsub(%r{[^a-zA-Z0-9._~/-]}) { |byte| format('%%%02X', byte.ord) }
        path = "/#{encoded}"
        if @bucket.include?('.')
          path = "/#{@bucket}#{path}"
        else
          host = "#{@bucket}.#{host}"
        end

        fetch(host, path)
      end

      private

      def fetch(host, path)
        request = Net::HTTP::Get.new(path, signed_headers(host, path).merge('Accept-Encoding' => 'identity'))
        http = Net::HTTP.new(host, 443)
        http.use_ssl = true
        http.open_timeout = 5
        http.read_timeout = 30
        http.max_retries = 0
        data = +''.b
        http.request(request) do |response|
          size = response.content_length
          raise 'Unexpected SES S3 response' unless response.code == '200' && (!size || size <= MAX_BYTES)

          response.read_body do |chunk|
            raise 'SES S3 message exceeds 40 MiB' if data.bytesize + chunk.bytesize > MAX_BYTES

            data << chunk
          end
          raise 'Empty or incomplete SES S3 message' if data.empty? || (size && size != data.bytesize)
        end
        data
      end

      # AWS Signature Version 4. The canonical path preserves every slash in the key.
      def signed_headers(host, path)
        timestamp = Time.now.utc.strftime('%Y%m%dT%H%M%SZ')
        scope = [timestamp[0, 8], @region, 's3', 'aws4_request']
        hash = Digest::SHA256.hexdigest('')
        headers = { 'host' => host, 'x-amz-content-sha256' => hash, 'x-amz-date' => timestamp }
        headers['x-amz-security-token'] = @token if @token.present?
        names = headers.keys.join(';')
        canonical = headers.map { |name, value| "#{name}:#{value}\n" }.join
        request = ['GET', path, '', canonical, names, hash].join("\n")
        input = ['AWS4-HMAC-SHA256', timestamp, scope.join('/'), Digest::SHA256.hexdigest(request)].join("\n")
        signing_key = scope.reduce("AWS4#{@secret}") { |key, value| OpenSSL::HMAC.digest('SHA256', key, value) }
        signature = OpenSSL::HMAC.hexdigest('SHA256', signing_key, input)
        headers['authorization'] = "AWS4-HMAC-SHA256 Credential=#{@key}/#{scope.join('/')}," \
                                   "SignedHeaders=#{names},Signature=#{signature}"
        headers
      end
    end
  end
end
