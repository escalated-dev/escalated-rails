# frozen_string_literal: true

require 'mail'

module Escalated
  module Mail
    module Adapters
      class BaseAdapter
        # Parse the incoming webhook/request into an InboundMessage.
        # Subclasses must implement this method.
        #
        # @param request [ActionDispatch::Request] the raw HTTP request
        # @return [Escalated::Mail::InboundMessage]
        def parse_request(request)
          raise NotImplementedError, "#{self.class.name}#parse_request must be implemented"
        end

        # Verify the authenticity of the incoming request (signature check, etc.).
        # Returns true if the request is valid, false otherwise.
        # Default implementation returns true (no verification).
        #
        # @param request [ActionDispatch::Request] the raw HTTP request
        # @return [Boolean]
        def verify_request(_request)
          true
        end

        # Human-readable adapter name for logging and storage
        #
        # @return [String]
        def adapter_name
          self.class.name.demodulize.underscore.sub(/_adapter\z/, '')
        end

        private

        # Safely extract a value from params, returning nil if missing
        def safe_param(params, key, default = nil)
          value = params[key]
          value.presence || default
        end

        # Parse a From header like "John Doe <john@example.com>" into a
        # [name, email] tuple. With no display name ("john@example.com",
        # "<john@example.com>", '"" <john@example.com>') the name is nil. The
        # email is '' when the header does not name exactly one mailbox.
        def parse_email_address(address_string)
          return [nil, nil] if address_string.blank?

          name, email = AddressParser.sender(address_string)
          [name.presence, email.downcase]
        end

        # The first address of a To header, its domain in lower case. The part
        # before the @ keeps its case, as it may hold a case-sensitive user id.
        def parse_recipient(address_string)
          AddressParser.first_email(address_string).sub(/@[^@]*\z/, &:downcase)
        end

        # The plain text body, HTML body and attached files of a raw RFC 822
        # message, read with the mail gem. Each file is a hash of filename,
        # content_type and data, which InboundEmailService saves within the
        # upload limits.
        def mime_parts(raw)
          message = ::Mail.read_from_string(raw)
          parts = message.multipart? ? message.all_parts : [message]
          bodies = parts.reject(&:attachment?)
          text = bodies.find { |part| part.mime_type.blank? || part.mime_type == 'text/plain' }
          html = bodies.find { |part| part.mime_type == 'text/html' }
          files = message.attachments.map do |part|
            { filename: part.filename, content_type: part.mime_type, data: part.body.decoded }
          end
          [text&.decoded.to_s, html&.decoded, files]
        end

        # Parse a comma-separated list of email addresses
        def parse_references(references_string)
          return [] if references_string.blank?

          references_string.scan(/<([^>]+)>/).flatten
        end
      end
    end
  end
end
