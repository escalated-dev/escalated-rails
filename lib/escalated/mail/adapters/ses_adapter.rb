# frozen_string_literal: true

require 'escalated/mail/ses_storage'
require 'mail'
require 'json'
require 'base64'
require 'digest'
require 'net/http'
require 'openssl'
require 'uri'

module Escalated
  module Mail
    module Adapters
      class SesAdapter < BaseAdapter
        # Parse an AWS SES/SNS inbound notification into an InboundMessage.
        #
        # SES sends notifications via SNS. The SNS message contains either:
        # 1. A SubscriptionConfirmation (must be confirmed)
        # 2. A Notification with the email content in the "Message" field
        #
        # The SES notification message contains:
        #   mail.source, mail.destination, mail.headers, mail.subject,
        #   content (base64 or S3 reference)
        #
        # For simplicity, this adapter handles the SNS notification format
        # where SES includes parsed email data.
        #
        # @param request [ActionDispatch::Request]
        # @return [Escalated::Mail::InboundMessage, nil]
        def parse_request(request)
          body = parse_sns_body(request)
          return nil unless body

          sns_type = body['Type']

          # Handle SNS subscription confirmation
          if sns_type == 'SubscriptionConfirmation'
            confirm_subscription(body)
            return nil
          end

          # Handle notification
          return nil unless sns_type == 'Notification'

          ses_message = parse_ses_message(body['Message'])
          return nil unless ses_message

          build_inbound_message(ses_message)
        end

        # Verify the SNS message signature.
        #
        # @param request [ActionDispatch::Request]
        # @return [Boolean]
        def verify_request(request)
          topic_arn = Escalated.configuration.ses_topic_arn
          if topic_arn.blank?
            Rails.logger.warn('Escalated: SES Topic ARN not configured — rejecting request.')
            return false
          end

          body = parse_sns_body(request)
          return false unless body

          # Verify the TopicArn matches
          message_topic_arn = body['TopicArn']
          return false unless message_topic_arn == topic_arn

          # Validate SNS message type
          message_type = body['Type']
          unless %w[SubscriptionConfirmation Notification UnsubscribeConfirmation].include?(message_type)
            Rails.logger.warn("[Escalated::SesAdapter] Unexpected SNS message type: #{message_type}")
            return false
          end

          # The topic ARN is not a secret, and agent replies by email trust
          # the SES receipt verdicts in the notification, so the signature
          # must check out against Amazon's signing certificate.
          unless valid_signature?(body)
            Rails.logger.warn('[Escalated::SesAdapter] SNS signature verification failed')
            return false
          end

          true
        end

        # The fields SNS signs, in order, per message type. Subject is signed
        # only when the notification has one.
        SIGNED_FIELDS = {
          'Notification' => %w[Message MessageId Subject Timestamp TopicArn Type],
          'SubscriptionConfirmation' => %w[Message MessageId SubscribeURL Timestamp Token TopicArn Type],
          'UnsubscribeConfirmation' => %w[Message MessageId SubscribeURL Timestamp Token TopicArn Type]
        }.freeze
        SIGNATURE_DIGESTS = { '1' => 'SHA1', '2' => 'SHA256' }.freeze
        CERT_CACHE_TTL = 1.hour

        private

        def valid_signature?(body)
          cert_url = body['SigningCertURL'] || body['SigningCertUrl']
          unless cert_url.is_a?(String) && valid_cert_url?(cert_url)
            Rails.logger.warn("[Escalated::SesAdapter] Missing or invalid SigningCertURL: #{cert_url.inspect}")
            return false
          end

          digest = SIGNATURE_DIGESTS[body['SignatureVersion'].to_s]
          return false unless digest

          signature = begin
            Base64.strict_decode64(body['Signature'].to_s)
          rescue ArgumentError
            nil
          end
          return false if signature.blank?

          string_to_sign = sns_string_to_sign(body)
          return false unless string_to_sign

          certificate = signing_certificate(cert_url)
          return false unless certificate

          certificate.public_key.verify(OpenSSL::Digest.new(digest), signature, string_to_sign)
        rescue OpenSSL::OpenSSLError
          false
        end

        def sns_string_to_sign(body)
          fields = SIGNED_FIELDS[body['Type']]
          return nil unless fields

          fields.each_with_object(+'') do |field, out|
            value = body[field]
            if value.nil?
              next if field == 'Subject'

              return nil
            end
            out << "#{field}\n#{value}\n"
          end
        end

        # Amazon's signing certificate, fetched without following redirects
        # and cached by URL.
        def signing_certificate(url)
          cache_key = "escalated:sns-cert:#{Digest::SHA256.hexdigest(url)}"
          pem = Rails.cache.read(cache_key)
          if pem.nil?
            uri = URI.parse(url)
            http = Net::HTTP.new(uri.host, uri.port)
            http.use_ssl = true
            http.open_timeout = 5
            http.read_timeout = 10
            response = http.request(Net::HTTP::Get.new(uri))
            unless response.code.to_i == 200
              Rails.logger.warn("[Escalated::SesAdapter] SNS signing certificate answered HTTP #{response.code}")
              return nil
            end
            pem = response.body.to_s
          end
          certificate = OpenSSL::X509::Certificate.new(pem)
          Rails.cache.write(cache_key, pem, expires_in: CERT_CACHE_TTL)
          certificate
        rescue OpenSSL::X509::CertificateError
          Rails.logger.warn('[Escalated::SesAdapter] SNS signing certificate is not a PEM certificate')
          nil
        rescue StandardError => e
          Rails.logger.warn("[Escalated::SesAdapter] Could not fetch the SNS signing certificate: #{e.class}")
          nil
        end

        def valid_cert_url?(url)
          valid_sns_url?(url) && URI.parse(url).path.to_s.end_with?('.pem')
        rescue URI::InvalidURIError
          false
        end

        def parse_sns_body(request)
          raw_body = request.raw_post
          JSON.parse(raw_body)
        rescue JSON::ParserError => e
          Rails.logger.error("[Escalated::SesAdapter] Failed to parse SNS body: #{e.message}")
          nil
        end

        def confirm_subscription(body)
          subscribe_url = body['SubscribeURL']

          unless subscribe_url.present? && valid_sns_url?(subscribe_url)
            Rails.logger.warn("Escalated: Rejected SNS SubscribeURL — not a valid Amazon SNS URL. url=#{subscribe_url}")
            return
          end

          Rails.logger.info("[Escalated::SesAdapter] Confirming SNS subscription: #{subscribe_url}")
          Thread.new do
            uri = URI.parse(subscribe_url)
            Net::HTTP.get(uri)
          rescue StandardError => e
            Rails.logger.error("[Escalated::SesAdapter] Failed to confirm subscription: #{e.message}")
          end
        end

        def valid_sns_url?(url)
          return false if url.blank?

          uri = URI.parse(url)
          # https on the default port, no userinfo, and an SNS host.
          uri.scheme == 'https' && uri.userinfo.nil? && !url.match?(%r{\Ahttps://[^/?#]*:\d}) &&
            uri.host.to_s.match?(/\Asns\.[a-z0-9-]+\.amazonaws\.com\z/)
        rescue URI::InvalidURIError
          false
        end

        def parse_ses_message(message_string)
          return nil if message_string.blank?

          JSON.parse(message_string)
        rescue JSON::ParserError => e
          Rails.logger.error("[Escalated::SesAdapter] Failed to parse SES message: #{e.message}")
          nil
        end

        def build_inbound_message(ses_message)
          mail_data = ses_message['mail'] || {}
          content = ses_message['content']
          action = ses_message.dig('receipt', 'action') || {}
          if content.present? && action['encoding'] == 'BASE64'
            content = Base64.strict_decode64(content.delete(" \t\r\n"))
          elsif content.blank? && action['type'] == 'S3'
            content = SesStorage.new.read(action)
          end

          headers = extract_headers(mail_data)
          from_email = mail_data['source'] || headers['From']
          from_name = nil

          # Parse the From header for a display name
          if headers['From'].present?
            from_name, parsed_email = parse_email_address(headers['From'])
            from_email = parsed_email if parsed_email.present?
          end

          to_email = Array(mail_data['destination']).first || headers['To']
          _, to_email = parse_email_address(to_email) if to_email.present?

          # Extract body from content (if raw email is provided)
          body_text, body_html, attachments = extract_body(content)

          InboundMessage.new(
            from_email: from_email,
            from_name: from_name,
            to_email: to_email,
            subject: headers['Subject'] || mail_data.dig('commonHeaders', 'subject') || '(no subject)',
            body_text: body_text,
            body_html: body_html,
            message_id: mail_data['messageId'] || headers['Message-ID'],
            in_reply_to: headers['In-Reply-To'],
            references: parse_references(headers['References']),
            headers: headers,
            attachments: attachments,
            authentication: authentication(ses_message)
          )
        end

        # Sender authentication from the SES receipt verdicts
        # (receipt.spfVerdict / dkimVerdict / dmarcVerdict). The SNS
        # notification is signed by AWS, so these are trusted; any
        # Authentication-Results header inside the message is not read.
        def authentication(ses_message)
          receipt = ses_message['receipt'].is_a?(Hash) ? ses_message['receipt'] : {}
          mail_data = ses_message['mail'].is_a?(Hash) ? ses_message['mail'] : {}

          dkim_signatures = Array(mail_data['headers']).filter_map do |header|
            next unless header.is_a?(Hash) && header['name'].to_s.casecmp?('DKIM-Signature')

            header['value'].to_s
          end

          SenderAuthentication.from_ses_receipt(receipt, mail_data['source']&.to_s, dkim_signatures) ||
            { source: SenderAuthentication::SOURCE_SES }
        end

        def extract_headers(mail_data)
          raw_headers = mail_data['headers']
          return {} unless raw_headers.is_a?(Array)

          raw_headers.each_with_object({}) do |header, hash|
            hash[header['name']] = header['value'] if header.is_a?(Hash)
          end
        end

        def extract_body(content)
          return ['', nil, []] if content.blank?
          return [content, nil, []] unless content.match?(/\A[^\r\n:]+:.*?\r?\n\r?\n/m)

          message = ::Mail.read_from_string(content)
          parts = message.multipart? ? message.all_parts : [message]
          bodies = parts.reject(&:attachment?)
          text = bodies.find { |part| part.mime_type.blank? || part.mime_type == 'text/plain' }
          html = bodies.find { |part| part.mime_type == 'text/html' }
          files = message.attachments.map do |part|
            { filename: part.filename, content_type: part.mime_type, data: part.body.decoded }
          end
          [text&.decoded.to_s, html&.decoded, files]
        end
      end
    end
  end
end
