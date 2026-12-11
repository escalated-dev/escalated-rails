# frozen_string_literal: true

require 'openssl'

module Escalated
  module Mail
    # Pure helpers for RFC 5322 Message-ID threading and signed Reply-To
    # addresses. Mirrors the NestJS reference
    # `escalated-nestjs/src/services/email/message-id.ts` and the Spring
    # / WordPress / .NET / Phoenix / Laravel ports.
    #
    # ## Message-ID format
    #   <ticket-{ticket_id}@{domain}>             initial ticket email
    #   <ticket-{ticket_id}-reply-{reply_id}@{domain}>  agent reply
    #
    # ## Signed Reply-To format
    #   reply+{ticket_id}.{hmac8}@{domain}
    #
    # The signed Reply-To carries ticket identity even when clients strip
    # our Message-ID / In-Reply-To headers — the inbound provider webhook
    # verifies the 8-char HMAC-SHA256 prefix before routing a reply to
    # its ticket.
    #
    # ## Agent Reply-To format (agent reply by email)
    #   reply+{ticket_id}.a{user_id}.{mac16}@{domain}
    #
    # Given only to a staff member's notifications. It names the ticket and
    # the recipient, and the MAC (the first 16 hex characters of
    # HMAC-SHA256 over "{ticket_id}|{user_id}|agent") binds the two, so it
    # cannot be edited to point at another ticket or another person. The
    # requester format above is unchanged.
    module MessageIdUtil
      module_function

      # Build an RFC 5322 Message-ID. Pass `nil` for `reply_id` on the
      # initial ticket email; the `-reply-{id}` tail is appended only
      # when `reply_id` is non-nil.
      def build_message_id(ticket_id, reply_id, domain)
        body = reply_id.nil? ? "ticket-#{ticket_id}" : "ticket-#{ticket_id}-reply-#{reply_id}"
        "<#{body}@#{domain}>"
      end

      # Extract the ticket id from a Message-ID we issued. Accepts the
      # header value with or without angle brackets. Returns `nil` when
      # the input doesn't match our shape.
      def parse_ticket_id_from_message_id(raw)
        return nil if raw.blank?

        if (m = raw.match(/ticket-(\d+)(?:-reply-\d+)?@/i))
          Integer(m[1])
        end
      rescue ArgumentError
        nil
      end

      # Build a signed Reply-To address of the form
      # `reply+{ticket_id}.{hmac8}@{domain}`.
      def build_reply_to(ticket_id, secret, domain)
        "reply+#{ticket_id}.#{sign(ticket_id, secret)}@#{domain}"
      end

      # Verify a reply-to address (full `local@domain` or just the local
      # part). Returns the ticket id on match, `nil` otherwise. Uses
      # `secure_compare` for timing-safe verification.
      def verify_reply_to(address, secret)
        return nil if address.blank?

        local = address.include?('@') ? address.split('@', 2).first : address
        return nil unless (m = local.match(/\Areply\+(\d+)\.([a-f0-9]{8})\z/i))

        ticket_id = Integer(m[1])
        expected = sign(ticket_id, secret)
        secure_compare(expected.downcase, m[2].downcase) ? ticket_id : nil
      rescue ArgumentError
        nil
      end

      # Hex characters of HMAC-SHA256 kept in an agent Reply-To (64 bits).
      AGENT_MAC_LENGTH = 16

      # User ids that may appear in an agent Reply-To. Anything else would
      # not be a valid email local part, so such a user keeps the requester
      # format instead.
      AGENT_USER_ID_PATTERN = '[A-Za-z0-9-]{1,64}'

      AGENT_LOCAL_PART = /\Areply\+(\d+)\.a(#{AGENT_USER_ID_PATTERN})\.(\h{#{AGENT_MAC_LENGTH}})\z/i

      # Build an agent Reply-To address of the form
      # `reply+{ticket_id}.a{user_id}.{mac16}@{domain}`, or nil when the
      # user id cannot be written into an address.
      def build_agent_reply_to(ticket_id, user_id, secret, domain)
        user_id = user_id.to_s
        return nil unless user_id.match?(/\A#{AGENT_USER_ID_PATTERN}\z/)

        "reply+#{ticket_id}.a#{user_id}.#{sign_agent(ticket_id, user_id, secret)}@#{domain}"
      end

      # Whether an address has the agent Reply-To shape. Says nothing about
      # whether its MAC is valid: use verify_agent_reply_to for that.
      def agent_reply_to?(address)
        !parse_agent_reply_to(address).nil?
      end

      # Verify an agent Reply-To (full address or local part). Returns
      # `[ticket_id, user_id]` when the MAC matches, `nil` otherwise. The
      # user id is returned as a string, spelled as in the address: it may
      # be an integer, a UUID or a ULID.
      def verify_agent_reply_to(address, secret)
        return nil if secret.to_s.empty?

        parsed = parse_agent_reply_to(address)
        return nil unless parsed

        ticket_id, user_id, mac = parsed
        secure_compare(sign_agent(ticket_id, user_id, secret), mac.downcase) ? [ticket_id, user_id] : nil
      end

      def parse_agent_reply_to(address)
        return nil if address.blank?

        at = address.rindex('@')
        local = at ? address[0...at] : address
        return nil unless (m = local.match(AGENT_LOCAL_PART))

        [Integer(m[1], 10), m[2], m[3]]
      rescue ArgumentError
        nil
      end

      # MAC for an agent Reply-To: HMAC-SHA256 over "{ticket_id}|{user_id}|agent",
      # first AGENT_MAC_LENGTH hex characters. The "agent" suffix keeps it
      # from ever equalling a MAC made for another purpose with the same key.
      def sign_agent(ticket_id, user_id, secret)
        OpenSSL::HMAC.hexdigest('SHA256', secret, "#{ticket_id}|#{user_id}|agent")[0, AGENT_MAC_LENGTH]
      end

      # 8-character HMAC-SHA256 prefix over the ticket id.
      def sign(ticket_id, secret)
        OpenSSL::HMAC.hexdigest('SHA256', secret, ticket_id.to_s)[0, 8]
      end

      # Timing-safe string comparison, equivalent to ActiveSupport's
      # ActiveSupport::SecurityUtils.secure_compare when available.
      def secure_compare(a, b)
        return false unless a.bytesize == b.bytesize

        l = a.unpack("C#{a.bytesize}")
        res = 0
        b.each_byte { |byte| res |= byte ^ l.shift }
        res.zero?
      end
    end
  end
end
