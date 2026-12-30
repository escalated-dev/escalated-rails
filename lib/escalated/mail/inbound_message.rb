# frozen_string_literal: true

module Escalated
  module Mail
    class InboundMessage
      attr_accessor :from_email, :from_name, :to_email, :subject,
                    :body_text, :body_html, :message_id, :in_reply_to,
                    :references, :headers, :attachments,
                    # Sender-authentication results from the receiving
                    # server, shaped as Escalated::Mail::SenderAuthentication
                    # describes (spf, dkim, dmarc, ...), or nil when the
                    # adapter has none.
                    :authentication

      RECIPIENT_HEADERS = %w[to delivered-to x-original-to].freeze

      def initialize(**attrs)
        @from_email = attrs[:from_email]
        @from_name = attrs[:from_name]
        @to_email = attrs[:to_email]
        @subject = attrs[:subject]
        @body_text = attrs[:body_text]
        @body_html = attrs[:body_html]
        @message_id = attrs[:message_id]
        @in_reply_to = attrs[:in_reply_to]
        @references = attrs[:references] || []
        @headers = attrs[:headers] || {}
        @attachments = attrs[:attachments] || []
        @authentication = attrs[:authentication]
      end

      # Every address this message was delivered to, as far as we can tell:
      # the adapter's recipient, then the To, Delivered-To and X-Original-To
      # headers, in that order, without duplicates (compared ignoring case;
      # the first spelling is kept, since a user id in the address may be
      # case-sensitive).
      def recipient_addresses
        values = [to_email]
        (headers || {}).each do |name, value|
          values.concat(Array(value)) if RECIPIENT_HEADERS.include?(name.to_s.downcase)
        end

        values.each_with_object({}) do |value, found|
          value.to_s.scan(/[^\s<>,;:"'()]+@[^\s<>,;:"'()]+/) { |address| found[address.downcase] ||= address }
        end.values
      end

      # The domain of the From address, lower-cased.
      def from_domain
        email = from_email.to_s
        at = email.rindex('@')
        at ? email[(at + 1)..].strip.downcase : ''
      end

      # Whether the message says it was sent automatically: an
      # out-of-office or other auto-reply (Auto-Submitted other than "no";
      # Precedence bulk, junk or auto_reply; X-Autoreply; X-Autorespond).
      # "Precedence: list" alone does not count.
      def auto_reply?
        values = (headers || {}).to_h { |name, value| [name.to_s.downcase, Array(value).join(' ').strip.downcase] }

        auto_submitted = values['auto-submitted'].to_s.split(';').first.to_s.strip
        return true if !auto_submitted.empty? && auto_submitted != 'no'
        return true if %w[bulk junk auto_reply].include?(values['precedence'].to_s)

        values['x-autoreply'].present? || values['x-autorespond'].present?
      end

      # Extract ticket reference from subject line (e.g., "Re: [ESC-2602-ABC123] Original subject")
      def ticket_reference
        match = subject&.match(/\[([A-Z0-9]+-\d{4}-[A-Z0-9]+)\]/)
        match ? match[1] : nil
      end

      # Strip the ticket reference tag from the subject for display
      def clean_subject
        return subject unless subject

        subject.gsub(/\s*\[[A-Z0-9]+-\d{4}-[A-Z0-9]+\]\s*/, '')
               .gsub(/\A\s*(Re|Fwd|Fw):\s*/i, '')
               .strip
      end

      # Determine the best body content to use as reply/description text
      def body
        if body_text.present?
          body_text.strip
        elsif body_html.present?
          strip_html(body_html).strip
        else
          ''
        end
      end

      # from_email is '' when the From header names no single sender. Such a
      # message is still accepted, as a guest ticket with no email address.
      def valid?
        !from_email.nil? && to_email.present? && subject.present?
      end

      def reply?
        in_reply_to.present? || ticket_reference.present?
      end

      def raw_headers_string
        return '' if headers.blank?

        headers.map { |k, v| "#{k}: #{v}" }.join("\n")
      end

      private

      def strip_html(html)
        # Basic HTML tag stripping — production systems may want a proper sanitizer
        text = html.gsub(%r{<br\s*/?>|</p>|</div>|</li>}i, "\n")
        text = text.gsub(/<[^>]+>/, '')
        text = text.gsub(/&nbsp;/i, ' ')
        text = text.gsub(/&amp;/i, '&')
        text = text.gsub(/&lt;/i, '<')
        text = text.gsub(/&gt;/i, '>')
        text = text.gsub(/&quot;/i, '"')
        text = text.gsub(/&#39;/i, "'")
        text.gsub(/\n{3,}/, "\n\n")
      end
    end
  end
end
