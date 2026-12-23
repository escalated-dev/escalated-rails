# frozen_string_literal: true

require 'openssl'

module Escalated
  module Mail
    module Adapters
      class MailgunAdapter < BaseAdapter
        # Parse a Mailgun inbound webhook into an InboundMessage.
        #
        # Mailgun POSTs multipart form data with fields:
        #   sender, from, recipient, subject, body-plain, body-html,
        #   Message-Id, In-Reply-To, References, message-headers, etc.
        #
        # @param request [ActionDispatch::Request]
        # @return [Escalated::Mail::InboundMessage]
        def parse_request(request)
          params = request.params

          from_name, from_email = parse_from(params)

          InboundMessage.new(
            from_email: from_email,
            from_name: from_name,
            to_email: safe_param(params, 'recipient'),
            subject: safe_param(params, 'subject', '(no subject)'),
            body_text: safe_param(params, 'body-plain'),
            body_html: safe_param(params, 'body-html'),
            message_id: safe_param(params, 'Message-Id'),
            in_reply_to: safe_param(params, 'In-Reply-To'),
            references: parse_references(safe_param(params, 'References')),
            headers: parse_headers(safe_param(params, 'message-headers')),
            attachments: extract_attachments(params),
            authentication: authentication(safe_param(params, 'message-headers'))
          )
        end

        # Sender authentication from the first Authentication-Results header
        # in message-headers, which Mailgun sends in message order, top first.
        # Only that one is read: it is the one the receiving server added, and
        # later ones arrived with the message. It counts only once its
        # authserv-id is trusted (see SenderAuthentication.evaluate).
        def authentication(headers_json)
          parsed = begin
            headers_json.is_a?(Array) ? headers_json : JSON.parse(headers_json.to_s)
          rescue JSON::ParserError
            nil
          end
          ordered = Array(parsed).select { |pair| pair.is_a?(Array) && pair.size == 2 }
          SenderAuthentication.from_ordered_headers(ordered.map { |name, value| [name.to_s, value.to_s] })
        end

        # Verify the Mailgun webhook signature.
        #
        # Mailgun sends: timestamp, token, signature
        # Signature = HMAC-SHA256(timestamp + token, signing_key)
        #
        # @param request [ActionDispatch::Request]
        # @return [Boolean]
        def verify_request(request)
          signing_key = Escalated.configuration.mailgun_signing_key
          if signing_key.blank?
            Rails.logger.warn('[Escalated::MailgunAdapter] Mailgun signing key not configured — rejecting webhook.')
            return false
          end

          params = request.params
          timestamp = params['timestamp'].to_s
          token = params['token'].to_s
          signature = params['signature'].to_s

          return false if timestamp.blank? || token.blank? || signature.blank?

          # Reject timestamps older than 5 minutes
          if (Time.current.to_i - timestamp.to_i).abs > 300
            Rails.logger.warn("[Escalated::MailgunAdapter] Webhook timestamp too old: #{timestamp}")
            return false
          end

          expected = OpenSSL::HMAC.hexdigest('SHA256', signing_key, "#{timestamp}#{token}")
          ActiveSupport::SecurityUtils.secure_compare(expected, signature)
        end

        private

        def parse_from(params)
          from_field = safe_param(params, 'from')
          if from_field
            parse_email_address(from_field)
          else
            [nil, safe_param(params, 'sender')]
          end
        end

        # The files a forwarding route posts as attachment-1 ... attachment-N,
        # in that order. Stored-message notifications list attachments as
        # URLs instead, which need the Mailgun API key and are not fetched.
        # The limits are checked by InboundEmailService.
        def extract_attachments(params)
          numbered = params.keys.filter_map do |key|
            index = key.to_s[/\Aattachment-(\d+)\z/, 1]
            [index.to_i, params[key]] if index
          end

          numbered.sort_by(&:first).filter_map do |_, file|
            next unless file.respond_to?(:read) && file.respond_to?(:original_filename)

            file.rewind if file.respond_to?(:rewind)
            { filename: file.original_filename.to_s, content_type: file.content_type.to_s, data: file.read.to_s }
          end
        end

        def parse_headers(headers_json)
          return {} if headers_json.blank?

          parsed = begin
            JSON.parse(headers_json)
          rescue JSON::ParserError
            []
          end

          # Mailgun sends headers as [[key, value], [key, value], ...]
          if parsed.is_a?(Array)
            parsed.each_with_object({}) { |pair, hash| hash[pair[0]] = pair[1] if pair.is_a?(Array) && pair.size >= 2 }
          else
            {}
          end
        end
      end
    end
  end
end
