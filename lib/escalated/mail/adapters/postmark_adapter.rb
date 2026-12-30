# frozen_string_literal: true

module Escalated
  module Mail
    module Adapters
      class PostmarkAdapter < BaseAdapter
        # Parse a Postmark inbound webhook into an InboundMessage.
        #
        # Postmark POSTs JSON with fields:
        #   From, FromName, FromFull, To, ToFull, Subject, TextBody, HtmlBody,
        #   MessageID, Headers, Attachments, etc.
        #
        # @param request [ActionDispatch::Request]
        # @return [Escalated::Mail::InboundMessage]
        def parse_request(request)
          params = request.params

          from_name, from_email = extract_sender(params)
          to_email = extract_to_email(params)
          headers = extract_headers(params)

          InboundMessage.new(
            from_email: from_email,
            from_name: from_name,
            to_email: to_email,
            subject: safe_param(params, 'Subject', '(no subject)'),
            body_text: safe_param(params, 'TextBody'),
            body_html: safe_param(params, 'HtmlBody'),
            message_id: safe_param(params, 'MessageID'),
            in_reply_to: headers['In-Reply-To'],
            references: parse_references(headers['References']),
            headers: headers,
            attachments: extract_attachments(params),
            authentication: authentication(params['Headers'])
          )
        end

        # Sender authentication from the first Authentication-Results header
        # in Postmark's Headers array, which lists the message's headers top
        # first. Only that one is read: it is the one the receiving server
        # added, and later ones arrived with the message. It counts only once
        # its authserv-id is trusted (see SenderAuthentication.evaluate).
        def authentication(raw_headers)
          ordered = Array(raw_headers).filter_map do |header|
            next unless header.respond_to?(:key?) && header.key?('Name') && header.key?('Value')

            [header['Name'].to_s, header['Value'].to_s]
          end
          SenderAuthentication.from_ordered_headers(ordered)
        end

        # Verify the Postmark inbound webhook.
        #
        # Postmark doesn't send a signature by default, but you can verify
        # the inbound token matches the configured one.
        #
        # @param request [ActionDispatch::Request]
        # @return [Boolean]
        def verify_request(request)
          token = Escalated.configuration.postmark_inbound_token.presence || Escalated::EscalatedSetting.get('postmark_inbound_token')
          if token.blank?
            Rails.logger.warn('Escalated: Postmark inbound token not configured — rejecting request.')
            return false
          end

          request_token = request.headers['X-Postmark-Token'].to_s
          ActiveSupport::SecurityUtils.secure_compare(request_token, token)
        end

        private

        # [name, email]. From is the whole header and FromFull one mailbox of
        # it, so when both are given they must name the same one.
        def extract_sender(params)
          from_full = params['FromFull'].is_a?(Hash) ? params['FromFull'] : nil
          name = from_full ? from_full['Name'].presence : safe_param(params, 'FromName')
          listed = (safe_param(params, 'From') || (from_full && from_full['Email'])).to_s
          return [name, nil] if listed.blank?

          sender_name, email = parse_email_address(listed)
          if from_full && from_full['Email'].present? && parse_email_address(from_full['Email'].to_s).last != email
            return [listed.first(255), '']
          end

          [email.present? ? name || (sender_name unless from_full) : sender_name, email]
        end

        def extract_to_email(params)
          to_full = params['ToFull']
          if to_full.is_a?(Array) && to_full.first.is_a?(Hash)
            to_full.first['Email']
          else
            safe_param(params, 'To')&.then { |t| parse_recipient(t) }
          end
        end

        # Postmark's Attachments array: Name, base64 Content, ContentType,
        # ContentLength and ContentID (set for inline images, which are
        # saved too). Entries that are not objects are ignored; the limits
        # are checked by InboundEmailService.
        def extract_attachments(params)
          Array(params['Attachments']).filter_map do |file|
            next unless file.is_a?(Hash)

            {
              filename: file['Name'].to_s,
              content_type: file['ContentType'].to_s,
              data: file['Content'].to_s.unpack1('m')
            }
          end
        end

        def extract_headers(params)
          raw_headers = params['Headers']
          return {} unless raw_headers.is_a?(Array)

          raw_headers.each_with_object({}) do |header, hash|
            hash[header['Name']] = header['Value'] if header.is_a?(Hash)
          end
        end
      end
    end
  end
end
