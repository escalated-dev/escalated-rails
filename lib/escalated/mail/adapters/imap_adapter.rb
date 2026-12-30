# frozen_string_literal: true

require 'digest'
require 'mail'
require 'net/imap'
require 'openssl'

module Escalated
  module Mail
    module Adapters
      class ImapAdapter < BaseAdapter
        # The IMAP adapter does not parse HTTP requests.
        # Instead, it provides methods to poll an IMAP mailbox.
        #
        # @param request [ActionDispatch::Request] unused for IMAP
        # @return [nil]
        def parse_request(request)
          raise NotImplementedError,
                'ImapAdapter does not support webhook parsing. Use #fetch_messages instead.'
        end

        # IMAP does not use webhook verification.
        def verify_request(_request)
          false
        end

        # Messages one poll takes unless told otherwise; the rest stay unread
        # for the next one.
        BATCH_LIMIT = 50

        # Refused downloads after which a poll stops. They do not count against
        # its limit, so they cannot keep it from the messages behind them.
        REFUSED_LIMIT = 50

        # Messages with an outcome from an earlier poll after which a poll
        # stops. They do not count against its limit either.
        RECORDED_LIMIT = 500

        # How long a poll that was killed keeps the mailbox.
        LOCK_TTL = 15.minutes

        # How long a run takes new messages. The rest of LOCK_TTL is for the
        # message in hand.
        HOLD_FOR = 10.minutes

        # Connect to the configured IMAP server and fetch unread messages,
        # marking each one read. Use #poll to mark a message read only once it
        # was handled.
        #
        # @return [Array<Escalated::Mail::InboundMessage>]
        def fetch_messages
          messages = []
          poll(limit: nil) do |message, error, mailbox_id|
            if message
              messages << message
            else
              Rails.logger.error("[Escalated::ImapAdapter] Failed to read #{mailbox_id}: #{error.message}")
            end
            message.present?
          end
          messages
        end

        # Yield unread messages one at a time, oldest first: the message (nil
        # when it could not be read), the error, and a text that names it in
        # the mailbox. A message is downloaded only when its turn comes, without
        # marking it read, and marked read only when the block returns true, or
        # :recorded for one that already had its outcome. The block's fourth
        # argument identifies the delivery, the same in every poll; nil when the
        # server gives no UIDVALIDITY.
        #
        # One run at a time polls a mailbox, held through Rails.cache. A run
        # stops after HOLD_FOR, or when its lock is gone, and leaves the rest
        # unread for the next one. A cache that stores nothing cannot hold a
        # mailbox; the poll then goes on without a lock.
        #
        # After a run that did not get through all of them, the next one goes on
        # with the messages after it, up to the newest there was when this pass
        # began, and then turns to the oldest again.
        #
        # @param limit [Integer, nil] most messages to yield; nil for all
        # @return [Integer] how many messages were unread
        def poll(limit: BATCH_LIMIT, &)
          config = imap_config
          lock_key = "escalated:imap_poll:#{Digest::SHA256.hexdigest(config.values_at(:host, :port, :username,
                                                                                      :mailbox).join("\n"))}"
          token = SecureRandom.hex(16)
          started = monotonic_now
          # The file store refuses to write over an expired lock until a read
          # has dropped it.
          Rails.cache.read(lock_key)
          unless Rails.cache.write(lock_key, token, unless_exist: true, expires_in: LOCK_TTL)
            Rails.logger.info('[Escalated::ImapAdapter] The mailbox is still being polled by another run')
            return 0
          end

          # Read back once: a cache that kept the lock must still have it later.
          expected = Rails.cache.read(lock_key).nil? ? [nil, token] : [token]
          begin
            poll_mailbox(config, limit, -> { holding?(started, lock_key, expected) }, &)
          ensure
            # Later than that, let it run out: it may be another run's by now.
            still_held = monotonic_now - started < HOLD_FOR && Rails.cache.read(lock_key) == token
            Rails.cache.delete(lock_key) if still_held
          end
        end

        # Mark a message as seen/read on the IMAP server.
        #
        # @param uid [Integer] the UID of the message to mark
        def mark_as_read(uid)
          config = imap_config
          imap = connect(config)
          return unless imap

          begin
            imap.login(config[:username], config[:password])
            imap.select(config[:mailbox])
            imap.uid_store(uid, '+FLAGS', [:Seen])
          rescue Net::IMAP::Error => e
            Rails.logger.error("[Escalated::ImapAdapter] Failed to mark message #{uid} as read: #{e.message}")
          ensure
            begin
              imap.logout
              imap.disconnect
            rescue StandardError
              # Ignore disconnect errors
            end
          end
        end

        private

        def poll_mailbox(config, limit, hold, &)
          imap = connect(config)
          return 0 unless imap

          unread = []
          begin
            imap.login(config[:username], config[:password])
            imap.select(config[:mailbox])
            unread = imap.uid_search(['UNSEEN']).to_a.sort
            take_messages(imap, config, unread, limit, hold, &) if unread.any?
          rescue Net::IMAP::Error => e
            Rails.logger.error("[Escalated::ImapAdapter] IMAP error: #{e.message}")
          ensure
            begin
              imap.logout
              imap.disconnect
            rescue StandardError
              # Ignore disconnect errors
            end
          end

          unread.size
        end

        def take_messages(imap, config, unread, limit, hold)
          validity = uid_validity(imap)
          taken = 0
          refused = 0
          recorded = 0
          position_key = "escalated:imap_position:#{delivery_id(config, validity, 0)}"
          position, newest = Rails.cache.read(position_key)
          ahead = newest ? unread.select { |uid| uid > position && uid <= newest } : []
          order = ahead + (unread - ahead)
          last = nil

          order.each do |uid|
            break if taken == limit || refused == REFUSED_LIMIT || recorded == RECORDED_LIMIT || !hold.call

            last = uid
            begin
              message, error = fetch_message(imap, uid)
            rescue Net::IMAP::NoResponseError, Net::IMAP::BadResponseError => e
              # The server would not hand it over now, which says nothing
              # about the message: it stays unread for the next poll.
              Rails.logger.warn("[Escalated::ImapAdapter] Could not download message #{uid}: #{e.message}")
              refused += 1
              next
            end
            # The download may have been slow, so check again.
            break unless hold.call

            mailbox_id = "IMAP UID #{uid}#{", UIDVALIDITY #{validity}" if validity}"
            delivery = delivery_id(config, validity, uid) if validity
            message.message_id ||= delivery if message
            outcome = yield(message, error, mailbox_id, delivery)
            outcome == :recorded ? recorded += 1 : taken += 1
            store_seen(imap, uid) if outcome
          end
        ensure
          # Also when a message ends the connection each time it is fetched.
          newest = unread.last unless ahead&.include?(last)
          save_position(position_key, last, newest, done: last == order&.last)
        end

        def save_position(key, last, newest, done:)
          return if last.nil?
          return Rails.cache.delete(key) if done

          Rails.cache.write(key, [last, newest], expires_in: 1.week)
        end

        # A refusal concerns this message only. It is offered again, and
        # recognised by its Message-ID.
        def store_seen(imap, uid)
          imap.uid_store(uid, '+FLAGS', [:Seen])
        rescue Net::IMAP::NoResponseError, Net::IMAP::BadResponseError => e
          Rails.logger.warn("[Escalated::ImapAdapter] Could not mark message #{uid} as read: #{e.message}")
        end

        # Whether this run may still take a message. The hold is never extended,
        # so no other run can have it while HOLD_FOR lasts; the cache is read in
        # case it was cleared.
        def holding?(started, lock_key, expected)
          return true if monotonic_now - started < HOLD_FOR && expected.include?(Rails.cache.read(lock_key))

          Rails.logger.warn('[Escalated::ImapAdapter] The hold on the mailbox ran out; stopped until the next poll')
          false
        end

        def monotonic_now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        # Stands in for a missing Message-ID, so a message offered again after
        # a run that died is recognised. The same for every poll of a mailbox.
        def delivery_id(config, validity, uid)
          key = [*config.values_at(:host, :port, :username, :mailbox), validity, uid].join("\n")
          "<imap-#{Digest::SHA256.hexdigest(key)}@escalated.invalid>"
        end

        # Names the mailbox's UIDs, or nil when the server does not give it.
        def uid_validity(imap)
          imap.responses('UIDVALIDITY', &:last)
        rescue StandardError
          nil
        end

        def imap_config
          config = Escalated.configuration
          {
            host: config.imap_host,
            port: config.imap_port || 993,
            encryption: config.imap_encryption || :ssl,
            username: config.imap_username,
            password: config.imap_password,
            mailbox: config.imap_mailbox || 'INBOX'
          }
        end

        def connect(config)
          return nil if config[:host].blank? || config[:username].blank? || config[:password].blank?

          ssl = %i[ssl tls].include?(config[:encryption])
          Net::IMAP.new(config[:host], port: config[:port], ssl: ssl)
        rescue SocketError, Errno::ECONNREFUSED, Net::IMAP::Error => e
          Rails.logger.error("[Escalated::ImapAdapter] Connection failed: #{e.message}")
          nil
        end

        # [message, nil], or [nil, error] for a message that cannot be read.
        # BODY.PEEK leaves it unread. A lost connection or a refusal of the
        # server is raised: it says nothing about the message.
        def fetch_message(imap, uid)
          data = Array(imap.uid_fetch(uid, ['BODY.PEEK[]'])).find { |item| item.attr['BODY[]'].present? }
          raise ArgumentError, 'The message could not be downloaded.' unless data

          [build_message(data.attr['BODY[]'], uid), nil]
        rescue Net::IMAP::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError
          raise
        rescue StandardError => e
          [nil, e]
        end

        def build_message(raw, uid)
          raw_headers, raw_body = raw.b.split(/\r?\n\r?\n/n, 2).map { |part| part.dup.force_encoding('UTF-8').scrub }
          headers = parse_raw_headers(raw_headers)

          from_name, from_email = parse_email_address(header_values(raw_headers, 'From').join(', '))
          body_text, body_html, attachments = extract_body_parts(raw, uid)

          InboundMessage.new(
            from_email: from_email,
            from_name: decode_header(from_name),
            to_email: recipient(raw_headers),
            subject: decode_header(header_values(raw_headers, 'Subject').first).presence || '(no subject)',
            # The raw body only when no part could be read, as it is raw MIME.
            body_text: body_text.presence || (raw_body if body_html.blank?),
            body_html: body_html,
            message_id: header_values(raw_headers, 'Message-ID').first,
            in_reply_to: header_values(raw_headers, 'In-Reply-To').first,
            references: parse_references(header_values(raw_headers, 'References').first),
            headers: headers,
            attachments: attachments,
            authentication: authentication(raw_headers)
          )
        end

        # To, or where the mail was delivered when that names no address, as in
        # a blind copy to "undisclosed-recipients:;".
        def recipient(raw_headers)
          %w[To Delivered-To X-Original-To].each do |name|
            email = parse_recipient(header_values(raw_headers, name).join(', '))
            return email if email.present?
          end
          ''
        end

        # Every value of a header, unfolded, top first; blank ones left out.
        def header_values(raw_headers, name)
          raw_headers.to_s.split(/\r?\n(?![ \t])/).filter_map do |field|
            key, value = field.split(':', 2)
            value.gsub(/\r?\n[ \t]+/, ' ').strip.presence if value && key.strip.casecmp?(name)
          end
        end

        # "=?UTF-8?Q?J=C3=BCrgen?=" as text.
        def decode_header(value)
          return value if value.blank?

          ::Mail::Encodings.value_decode(value).to_s.scrub.squish
        rescue StandardError
          value
        end

        # Sender authentication from the topmost Authentication-Results
        # header, the one the mailbox's own server added on delivery. Headers
        # below it arrived with the message and could have been written by
        # the sender. It counts only once its authserv-id is trusted (see
        # SenderAuthentication.evaluate).
        def authentication(raw_headers)
          ordered = raw_headers.to_s.split(/\r?\n(?![ \t])/).filter_map do |field|
            name, value = field.split(':', 2)
            next if value.nil?

            [name, value.gsub(/\r?\n[ \t]+/, ' ').strip]
          end
          SenderAuthentication.from_ordered_headers(ordered)
        end

        def parse_raw_headers(raw_headers)
          return {} if raw_headers.blank?

          headers = {}
          current_key = nil
          current_value = nil

          raw_headers.each_line do |line|
            if line =~ /\A(\S+):\s*(.*)/
              headers[current_key] = current_value.strip if current_key
              current_key = ::Regexp.last_match(1)
              current_value = ::Regexp.last_match(2)
            elsif line =~ /\A\s+(.*)/
              # Continuation of previous header
              current_value = "#{current_value} #{::Regexp.last_match(1)}" if current_key
            end
          end

          headers[current_key] = current_value.strip if current_key
          headers
        end

        # The text and HTML bodies and the attached files, read from the MIME
        # parts with the mail gem, so nested multipart, transfer encodings and
        # text attachments are handled. If the message cannot be parsed, the
        # caller falls back to the raw body and no files are saved.
        def extract_body_parts(rfc822, uid)
          return ['', nil, []] if rfc822.blank?

          body_text, body_html, attachments = mime_parts(rfc822)
          [body_text.strip, body_html&.strip, attachments]
        rescue StandardError => e
          Rails.logger.warn(
            "[Escalated::ImapAdapter] Could not read the MIME parts of message #{uid}: #{e.class}: #{e.message}"
          )
          ['', nil, []]
        end
      end
    end
  end
end
