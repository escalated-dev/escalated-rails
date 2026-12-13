# frozen_string_literal: true

module Escalated
  module Mail
    # Sender-authentication results for an inbound message, and the rule an
    # agent's emailed reply must pass.
    #
    # Adapters fill InboundMessage#authentication with the hash these helpers
    # build:
    #
    #   {
    #     source: 'ses' | 'authentication-results',
    #     authserv_id: 'mx.example.com' | nil,   # header source only
    #     spf: 'pass' | 'fail' | 'softfail' | 'neutral' | 'none' | ... | nil,
    #     spf_domain: 'bounce.example.com' | nil, # smtp.mailfrom domain
    #     dkim: 'pass' | 'fail' | ... | nil,
    #     dkim_domains: ['example.com'],          # d= of passing signatures
    #     dmarc: 'pass' | 'fail' | ... | nil,
    #     dmarc_domain: 'example.com' | nil       # header.from
    #   }
    #
    # Which results count (evaluate): SES verdicts always; an
    # Authentication-Results header only when its authserv-id is on the
    # configured trusted list, so with no list set, header results never pass.
    #
    # The rule: DMARC passes, or SPF and DKIM both pass for domains aligned
    # with the From domain. "Aligned" here is the From domain itself or a
    # subdomain of it, which is how DMARC's relaxed mode treats the common
    # case without needing the public suffix list.
    module SenderAuthentication
      SOURCE_SES = 'ses'
      SOURCE_HEADER = 'authentication-results'

      # The sender is proven for the From domain.
      RESULT_PASS = 'pass'
      # The results are trusted but do not prove the sender, or are missing.
      RESULT_FAIL = 'fail'
      # Header results (Postmark, Mailgun, IMAP) with no trusted authserv-id
      # configured: nothing says which Authentication-Results header our own
      # side wrote, so none is trusted.
      RESULT_NOT_CONFIGURED = 'not_configured'

      module_function

      # Parse one Authentication-Results header value (RFC 8601).
      #
      # Only pass the first such header on the message: the receiving MTA
      # adds its own at the top, and anything below it came with the message
      # and could have been written by the sender. Even the first one is only
      # trusted once its authserv-id is configured (see evaluate), because
      # not every provider adds a header of its own.
      def from_authentication_results(header)
        return nil if header.nil? || header.to_s.strip.empty?

        parts = strip_comments(header.to_s).split(';').map(&:strip)
        authserv_id = parts.shift.to_s.split(/\s+/).first.to_s.downcase

        result = {
          source: SOURCE_HEADER,
          authserv_id: authserv_id.empty? ? nil : authserv_id,
          spf: nil, spf_domain: nil,
          dkim: nil, dkim_domains: [],
          dmarc: nil, dmarc_domain: nil
        }

        parts.each do |part|
          next unless (m = part.match(/\A([a-z0-9_-]+)\s*=\s*([a-z0-9_-]+)(.*)\z/im))

          read_method(result, m[1].downcase, m[2].downcase, properties(m[3]))
        end

        result[:dkim_domains] = result[:dkim_domains].uniq
        result
      end

      def read_method(result, method, value, properties)
        case method
        when 'spf'
          return unless result[:spf].nil?

          result[:spf] = value
          result[:spf_domain] = domain_of(properties['smtp.mailfrom'] || properties['smtp.helo'])
        when 'dkim'
          # A message can carry several signatures; any one that passes
          # counts, and its domain is what alignment checks.
          if value == 'pass'
            domain = domain_of(properties['header.d'] || properties['header.i'])
            result[:dkim_domains] << domain if domain
            result[:dkim] = 'pass'
          elsif result[:dkim].nil?
            result[:dkim] = value
          end
        when 'dmarc'
          return unless result[:dmarc].nil?

          result[:dmarc] = value
          result[:dmarc_domain] = domain_of(properties['header.from'])
        end
      end

      # Build results from an SES receipt (receipt.spfVerdict.status and so
      # on). SES signs the SNS notification, so these verdicts are trusted.
      #
      # SES reports verdicts without domains. The SPF domain is taken from
      # the envelope sender (mail.source). A DKIM domain is recorded only
      # when the message carries exactly one DKIM-Signature, so the passing
      # signature is known to be that one.
      def from_ses_receipt(receipt, envelope_from, dkim_signatures = [])
        receipt = {} unless receipt.is_a?(Hash)
        status = lambda do |key|
          verdict = receipt[key]
          verdict.is_a?(Hash) && verdict['status'].is_a?(String) ? verdict['status'].downcase : nil
        end

        spf = status.call('spfVerdict')
        dkim = status.call('dkimVerdict')
        dmarc = status.call('dmarcVerdict')
        return nil if spf.nil? && dkim.nil? && dmarc.nil?

        dkim_domains = []
        if dkim == 'pass' && dkim_signatures.size == 1 &&
           (m = dkim_signatures.first.to_s.match(/(?:\A|;)\s*d\s*=\s*([^;\s]+)/i))
          dkim_domains << m[1].chomp('.').downcase
        end

        {
          source: SOURCE_SES, authserv_id: nil,
          spf: spf, spf_domain: domain_of(envelope_from),
          dkim: dkim, dkim_domains: dkim_domains,
          dmarc: dmarc, dmarc_domain: nil
        }
      end

      # Find the first Authentication-Results header in an ordered list of
      # [name, value] pairs (top of the message first) and parse it.
      def from_ordered_headers(ordered_headers)
        ordered_headers.each do |name, value|
          return from_authentication_results(value.to_s) if name.to_s.strip.casecmp?('Authentication-Results')
        end
        nil
      end

      # Judge the sender of a message.
      #
      # SES receipt verdicts come from Amazon in a signed notification and
      # are always used. An Authentication-Results header is only trusted
      # when trusted_authserv_ids is set and names the header's authserv-id:
      # a provider that adds no header of its own would otherwise pass on a
      # header the sender wrote. With the list empty, header results (and
      # missing results) give RESULT_NOT_CONFIGURED.
      #
      # Passing means DMARC passed (for the From domain, when the result
      # names one), or SPF and DKIM both passed with domains aligned to the
      # From domain (equal, or a subdomain of it).
      def evaluate(authentication, from_domain, trusted_authserv_ids = [])
        if authentication.is_a?(Hash) && authentication[:source] == SOURCE_SES
          return RESULT_NOT_CONFIGURED if authentication.values_at(:spf, :dkim, :dmarc).all?(&:nil?)
        else
          return RESULT_NOT_CONFIGURED if trusted_authserv_ids.empty?
          return RESULT_FAIL unless authentication.is_a?(Hash) &&
                                    trusted_authserv_ids.include?(authentication[:authserv_id].to_s.downcase)
        end

        results_pass?(authentication, from_domain) ? RESULT_PASS : RESULT_FAIL
      end

      def passes?(authentication, from_domain, trusted_authserv_ids = [])
        evaluate(authentication, from_domain, trusted_authserv_ids) == RESULT_PASS
      end

      def results_pass?(authentication, from_domain)
        from_domain = from_domain.to_s.strip.downcase
        return false if from_domain.empty?

        if authentication[:dmarc] == 'pass'
          dmarc_domain = authentication[:dmarc_domain]
          return dmarc_domain.nil? || aligned?(dmarc_domain, from_domain)
        end

        return false unless authentication[:spf] == 'pass' && authentication[:dkim] == 'pass'

        spf_domain = authentication[:spf_domain]
        return false if spf_domain.nil? || !aligned?(spf_domain, from_domain)

        Array(authentication[:dkim_domains]).any? { |domain| aligned?(domain.to_s, from_domain) }
      end

      # The authenticated domain is the From domain or a subdomain of it.
      def aligned?(authenticated_domain, from_domain)
        authenticated_domain = authenticated_domain.to_s.strip.chomp('.').downcase
        from_domain = from_domain.to_s.strip.chomp('.').downcase
        return false if authenticated_domain.empty? || from_domain.empty?

        authenticated_domain == from_domain || authenticated_domain.end_with?(".#{from_domain}")
      end

      # The domain part of an address, `@domain`, or a bare domain.
      def domain_of(value)
        value = value.to_s.strip.delete_prefix('"').delete_suffix('"').delete('<>').strip
        return nil if value.empty?

        at = value.rindex('@')
        domain = (at ? value[(at + 1)..] : value).chomp('.').downcase
        domain.empty? ? nil : domain
      end

      # property => value, e.g. 'header.d' => 'example.com'
      def properties(text)
        text.to_s.scan(/([a-z]+\.[a-z0-9_-]+)\s*=\s*("[^"]*"|[^\s;]+)/i)
            .each_with_object({}) do |(name, value), found|
          found[name.downcase] ||= value.delete_prefix('"').delete_suffix('"')
        end
      end

      # Remove RFC 5322 comments, e.g. "(sender IP is 192.0.2.1)".
      def strip_comments(value)
        out = +''
        depth = 0
        quoted = false
        chars = value.chars
        i = 0
        while i < chars.length
          char = chars[i]
          if char == '\\' && i + 1 < chars.length
            out << char << chars[i + 1] if depth.zero?
            i += 2
            next
          end
          if char == '"' && depth.zero?
            quoted = !quoted
          elsif !quoted && char == '('
            depth += 1
            i += 1
            next
          elsif !quoted && char == ')' && depth.positive?
            depth -= 1
            i += 1
            next
          end
          out << char if depth.zero?
          i += 1
        end
        out
      end
    end
  end
end
