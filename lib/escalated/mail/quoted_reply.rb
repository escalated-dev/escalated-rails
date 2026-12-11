# frozen_string_literal: true

require 'nokogiri'

module Escalated
  module Mail
    # Cuts the quoted history off an emailed reply, so only the new text is
    # saved on the ticket.
    #
    # The cut is made at the earliest of:
    #
    #  1. the marker line every notification carries while agent replies or
    #     requester stripping are on: "##- Reply above this line -##" (the
    #     words are translated; any line between "##-" and "-##" counts);
    #  2. a "-----Original Message-----" line (Outlook desktop, Lotus);
    #  3. an "On <date>, <name> wrote:" line (Gmail, Apple Mail, Thunderbird),
    #     also when a client wraps it over two or three lines or quotes it
    #     with ">";
    #  4. an Outlook header block: a "From:" line followed within four lines
    #     by "Sent:" or "Date:", together with the "____" rule above it.
    #
    # Lines 2 to 4 are also matched in German, French, Spanish, Dutch and
    # Italian. Text above the cut is kept as written. If nothing is left
    # above the cut (someone replied below the quote), the body is kept whole
    # by default rather than losing what they wrote.
    #
    # HTML bodies are cut with the DOM: at the first quote container Gmail,
    # Apple Mail or Outlook writes (gmail_quote, blockquote type=cite,
    # divRplyFwdMsg, the Outlook border-top header div) or the first text
    # matching the lines above. The markup above the cut keeps its formatting.
    #
    # Agent replies pass keep_whole_if_empty: false, so a reply with nothing
    # above the quote comes back empty and is rejected instead of posting
    # the quoted notification back to the customer.
    module QuotedReply
      # A marker line, possibly quoted with ">" by the replying client.
      MARKER_PATTERN = /\A[\s>\u{FEFF}\u{200B}]*##-.*-##\s*\z/

      ORIGINAL_MESSAGE_NAMES = ['Original Message', 'Ursprüngliche Nachricht', "Message d'origine",
                                'Mensaje original', 'Oorspronkelijk bericht', 'Messaggio originale'].freeze
      ORIGINAL_MESSAGE_PATTERN = /\A[\s>]*-{2,}\s*(#{Regexp.union(ORIGINAL_MESSAGE_NAMES).source})\s*-{2,}\s*\z/i

      # A complete attribution line ending in "wrote:" (or a translation).
      WROTE_PATTERN = /\A[\s>]*(On|Am|Le|El|Op|Il)\s.+(wrote|schrieb|a écrit|escribió|schreef|ha scritto)\s*:\s*\z/i
      WROTE_START_PATTERN = /\A[\s>]*(On|Am|Le|El|Op|Il)\s.+/i
      WROTE_END_PATTERN = /(wrote|schrieb|a écrit|escribió|schreef|ha scritto)\s*:\s*\z/i

      HEADER_FROM_PATTERN = /\A[\s>]*\*?(From|Von|De|Van|Da)\s*:\*?\s*\S/i
      HEADER_SENT_NAMES = %w[Sent Date Gesendet Datum Envoyé Enviado Fecha Verzonden Inviato Data].freeze
      HEADER_SENT_PATTERN = /\A[\s>]*\*?(#{HEADER_SENT_NAMES.join('|')})\s*:\*?\s*\S/i
      RULE_PATTERN = /\A[\s>]*_{8,}\s*\z/

      LINE_BREAK = /\r\n|\r|\n/

      module_function

      # The marker line put at the top of notifications.
      def marker_line
        "##- #{I18n.t('escalated.mailer.reply_marker')} -##"
      end

      # Cut quoted history from a plain-text body.
      def strip_text(text, keep_whole_if_empty: true)
        text = text.to_s
        lines = text.split(LINE_BREAK, -1)
        cut = cut_line(lines)
        return text if cut.nil?

        kept = lines[0...cut].join("\n").rstrip
        return keep_whole_if_empty ? text : '' if kept.strip.empty?

        kept
      end

      # Cut quoted history from an HTML body.
      def strip_html(html, keep_whole_if_empty: true)
        html = html.to_s
        return html if html.strip.empty?

        document = Nokogiri::HTML4(html, nil, 'UTF-8')
        # A full document (Outlook, Apple Mail) or a fragment, which the
        # parser puts in a <body> of its own: work inside the body.
        root = document.at('body')
        return html if root.nil?

        start = first_quote_node(root)
        return html if start.nil?

        remove_from(start, root)

        kept = root.children.map { |child| child.to_html(encoding: 'UTF-8') }.join.rstrip
        return keep_whole_if_empty ? html : '' if root.text.strip.empty?

        kept
      end

      # Index of the first line of quoted history, or nil.
      def cut_line(lines)
        lines.each_with_index do |line, i|
          return include_rule_above(lines, i) if line.match?(MARKER_PATTERN) || line.match?(ORIGINAL_MESSAGE_PATTERN)
          return i if line.match?(WROTE_PATTERN)
          return i if wrapped_attribution?(lines, i)
          return include_rule_above(lines, i) if outlook_header_block?(lines, i)
        end
        nil
      end

      # Gmail wraps a long attribution: "On ..., Name <" / "address> wrote:".
      def wrapped_attribution?(lines, index)
        return false unless lines[index].match?(WROTE_START_PATTERN)

        ((index + 1)..[index + 2, lines.size - 1].min).each do |j|
          break if lines[j].strip.empty?
          return true if lines[j].match?(WROTE_END_PATTERN)
        end
        false
      end

      def outlook_header_block?(lines, index)
        return false unless lines[index].match?(HEADER_FROM_PATTERN)

        ((index + 1)..[index + 4, lines.size - 1].min).any? { |j| lines[j].match?(HEADER_SENT_PATTERN) }
      end

      # Move a cut up to an Outlook "________" rule just above it, skipping
      # blank lines between them.
      def include_rule_above(lines, index)
        (index - 1).downto(0) do |k|
          next if lines[k].strip.empty?

          return lines[k].match?(RULE_PATTERN) ? k : index
        end
        index
      end

      # The first quote container or quoted-history text, in document order.
      def first_quote_node(root)
        stack = root.children.to_a.reverse
        until stack.empty?
          node = stack.pop
          return node if node.element? && quote_container?(node)
          return node if node.text? && quoted_text?(node.content)

          stack.concat(node.children.to_a.reverse)
        end
        nil
      end

      def quoted_text?(text)
        text.split(LINE_BREAK).any? do |line|
          line.match?(MARKER_PATTERN) || line.match?(ORIGINAL_MESSAGE_PATTERN) || line.match?(WROTE_PATTERN)
        end
      end

      def quote_container?(element)
        tag = element.name.downcase
        css_class = " #{element['class'].to_s.downcase} "
        id = element['id'].to_s.downcase
        style = element['style'].to_s.downcase.gsub(/\s+/, '')

        css_class.include?(' gmail_quote ') ||                                  # Gmail
          (tag == 'blockquote' && element['type'].to_s.casecmp?('cite')) ||     # Apple Mail, Thunderbird
          css_class.include?(' moz-cite-prefix ') ||                            # Thunderbird attribution
          %w[divrplyfwdmsg appendonsend].include?(id) ||                        # Outlook on the web / new Outlook
          css_class.include?(' outlookmessageheader ') ||
          (tag == 'div' && style.include?('border:none;border-top:solid')) # Outlook desktop header block
      end

      # Remove a node and everything after it in document order, up to the root.
      def remove_from(node, root)
        current = node
        while current && current != root
          parent = current.parent
          current.next_sibling.remove while current.next_sibling
          current.remove if current == node
          current = parent
        end
      end
    end
  end
end
