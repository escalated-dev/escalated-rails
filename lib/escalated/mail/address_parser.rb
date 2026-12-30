# frozen_string_literal: true

module Escalated
  module Mail
    # Reads the mailboxes in an RFC 5322 address header (From, To).
    #
    # Text in a quoted display name or a comment is never taken for an address.
    # One pass over the value; a quote, comment or angle bracket that is never
    # closed is ordinary text, as providers also hand over decoded names.
    module AddressParser
      ADDRESS = /\A(?:"(?:[^"\\\x00-\x1F]|\\[^\x00-\x1F])*+"|[^\s"<>()@,;:\\]++)@[^\s"<>()@,;:\\]++\z/n

      # How long a comment between angle brackets may be. Bounds the search for
      # its end, which may be made again for every bracket.
      COMMENT_LIMIT = 100

      module_function

      # [name, email] of the one sender of a message. When the value names
      # several mailboxes, or none, the email is '' and the name holds the text
      # as it was sent, so nobody is taken for the sender.
      def sender(value)
        mailboxes = parse(value)
        return mailboxes.first if mailboxes.size == 1 && mailboxes.first.last != ''

        [value.to_s.scrub.squish.first(255), '']
      end

      # The first address in a recipient list, or ''.
      def first_email(value)
        parse(value).map(&:last).find { |email| email != '' } || ''
      end

      # Every mailbox in the value as [name, email]. A mailbox whose address
      # cannot be told apart (two bracketed addresses under one name, or an
      # entry with an @ that is not exactly an address) has an empty email.
      # rubocop:disable-next Metrics/MethodLength, Metrics/BlockNesting -- one scanner loop
      def parse(value)
        value = value.to_s.scrub.b
        mailboxes = []
        # name is for display; bare keeps quotes, for an address without brackets.
        name = +''.b
        bare = +''.b
        angles = []
        # Whether bare has an @ outside quotes.
        at = false
        unclosed = {}
        index = 0

        while index <= value.length
          char = value[index] || ','

          if index == value.length || [',', ';'].include?(char)
            email = mailbox_address(angles, bare)
            if angles.any? || email != '' || at
              mailboxes << [angles.empty? ? '' : clean(name), text(email)]
              name = +''.b
              angles = []
              at = false
            else
              # "Doe, Jane <jane@example.com>": still part of the name.
              name << char
            end
            bare = +''.b
            index += 1
            next
          end

          if ['"', '(', '<'].include?(char) && !unclosed[char]
            ending = closing(value, index)
            if ending
              inner = value[(index + 1)...ending]
              if char == '"'
                name << inner.gsub(/\\(.)/mn, '\1')
                bare << '"' << inner << '"'
              elsif char == '<'
                angles << inner
                # From here on, bare is what follows the brackets.
                bare = +''.b
                at = false
              else
                # A comment separates what is around it, as a space does.
                bare << ' '
              end
              index = ending + 1
              next
            end
            unclosed[char] = true
          end

          name << char
          # "Team: a@example.com, b@example.com;" names a group first.
          if char == ':' && !at
            bare = +''.b
          else
            bare << char
            at ||= char == '@'
          end
          index += 1
        end

        mailboxes
      end

      # Position of the character closing the quote, comment or bracket at start.
      def closing(value, start, stop = value.length)
        open = value[start]
        depth = 1
        quoted = false
        comments = open == '<'
        index = start + 1

        while index < stop
          char = value[index]
          if char == '\\' && (open != '<' || quoted)
            index += 1
          elsif open == '"'
            return index if char == '"'
          elsif open == '('
            depth += 1 if char == '('
            depth -= 1 if char == ')'
            return index if depth.zero?
          elsif char == '"'
            quoted = !quoted
          elsif char == '(' && !quoted && comments
            ending = closing(value, index, [index + COMMENT_LIMIT, value.length].min)
            ending ? index = ending : comments = false
          elsif char == '>' && !quoted
            return index
          end
          index += 1
        end

        nil
      end

      def mailbox_address(angles, bare)
        return address(bare) if angles.empty?

        angles.size == 1 && bare.exclude?('@') ? address(without_comments(angles.first)) : ''
      end

      # Each comment outside quotes as a space, so one inside an address does
      # not join its parts. An unclosed quote or comment leaves the text as is.
      def without_comments(value)
        result = +''.b
        index = 0

        while index < value.length
          ending = ['"', '('].include?(value[index]) ? closing(value, index) : index
          return value unless ending

          result << (value[index] == '(' ? ' ' : value[index..ending])
          index = ending + 1
        end

        result
      end

      # The address in the text, or '' when it is not exactly one.
      def address(candidate)
        candidate = candidate.strip
        candidate.match?(ADDRESS) ? candidate : ''
      end

      def clean(name)
        text(name).squish
      end

      def text(bytes)
        bytes.dup.force_encoding(Encoding::UTF_8).scrub
      end

      private_class_method :parse, :closing, :mailbox_address, :without_comments, :address, :clean, :text
    end
  end
end
