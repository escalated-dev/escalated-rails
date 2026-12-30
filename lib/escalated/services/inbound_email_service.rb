# frozen_string_literal: true

module Escalated
  module Services
    class InboundEmailService
      ALLOWED_TAGS = %w[p br b strong i em u a ul ol li h1 h2 h3 h4 h5 h6 blockquote pre code table thead tbody tr th
                        td img hr div span sub sup].freeze

      BLOCKED_EXTENSIONS = %w[
        exe bat cmd com msi scr pif vbs vbe
        js jse wsf wsh ps1 psm1 psd1 reg
        cpl hta inf lnk sct shb sys drv
        php phtml php3 php4 php5 phar
        sh bash csh ksh pl py rb
        dll so dylib
      ].freeze

      # How long a record may stay pending before a redelivery takes it over.
      ABANDONED_AFTER = 10.minutes

      # Errors of the database rather than of the message, such as a lost
      # connection, a lock timeout or a deadlock. The exceptions are values the
      # database will never take.
      DATABASE_ERRORS = [ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid].freeze
      REFUSED_VALUES = [ActiveRecord::ValueTooLong, ActiveRecord::RangeError, ActiveRecord::NotNullViolation].freeze

      class << self
        # Process an inbound email message and create/reply to a ticket.
        #
        # @param message [Escalated::Mail::InboundMessage] the parsed email message
        # @param adapter_name [String] the name of the adapter that parsed this message
        # @param retry_later [Boolean] raise a database error and keep no
        #   record, for a caller that will offer the message again
        # @return [Escalated::InboundEmail] the inbound email record
        def process(message, adapter_name: 'unknown', retry_later: false)
          unless Escalated.configuration.inbound_email_enabled
            Rails.logger.info('[Escalated::InboundEmailService] Inbound email is disabled, skipping')
            return nil
          end

          unless message.valid?
            Rails.logger.warn('[Escalated::InboundEmailService] Invalid message: missing required fields')
            return nil
          end

          # A provider redelivering a message gets the record already kept for
          # it: message_id is unique, so creating a second one would raise and
          # answer 500 on every retry.
          if message.message_id.present?
            existing = Escalated::InboundEmail.find_by(message_id: message.message_id)
            abandoned = existing && take_over_abandoned?(existing)
            if existing && !abandoned
              Rails.logger.info("[Escalated::InboundEmailService] Duplicate message_id: #{message.message_id}")
              return existing
            end
          end

          # Create the inbound email record for tracking
          inbound_email = abandoned ? existing : create_inbound_record(message, adapter_name)

          # Check for duplicate by message_id
          if inbound_email.duplicate?
            Rails.logger.info("[Escalated::InboundEmailService] Duplicate message_id: #{message.message_id}")
            inbound_email.mark_failed!("Duplicate message_id: #{message.message_id}")
            return inbound_email
          end

          begin
            handle(message, inbound_email, retry_later: retry_later)
          rescue StandardError => e
            Rails.logger.error(
              '[Escalated::InboundEmailService] Failed to process message: ' \
              "#{e.message}\n#{e.backtrace&.first(5)&.join("\n")}"
            )
            if retry_later && database_error?(e)
              forget(inbound_email)
              raise
            end

            inbound_email.mark_failed!(e.message)
          end

          inbound_email
        end

        # Whether the database, not the message, is the reason for the error.
        def database_error?(error)
          DATABASE_ERRORS.any? { |type| error.is_a?(type) } && REFUSED_VALUES.none? { |type| error.is_a?(type) }
        end

        # Record a message that could not be read or saved, so a poller can
        # count it as handled. Holds only what fits in any database; the message
        # itself stays in the mailbox, where mailbox_id names it. With a
        # message_id a message offered again keeps its one record.
        #
        # @return [Escalated::InboundEmail]
        def record_unreadable(adapter_name, error, message: nil, mailbox_id: nil, message_id: nil)
          text = ->(value, limit) { value.to_s.dup.force_encoding('UTF-8').scrub.delete("\u0000").first(limit) }

          record = Escalated::InboundEmail.find_by(message_id: message_id) if message_id
          record ||= Escalated::InboundEmail.new(message_id: message_id)
          record.update!(
            from_email: text.call(message&.from_email, 250),
            to_email: text.call(message&.to_email, 250).presence || '(unknown)',
            subject: text.call(message&.subject, 200).presence || '(unreadable message)',
            adapter: adapter_name,
            status: :failed,
            error_message: text.call([mailbox_id, error.message].compact.join(': '), 1000),
            processed_at: Time.current
          )
          record
        end

        # Reopen a resolved or closed ticket after an emailed reply, as
        # reopen_on_reply says for this kind of reply (:requester or :agent):
        # always (resolved or closed), resolved_only, or never.
        def reopen_after_reply(ticket, kind, actor)
          reopen = case Support::InboundEmailSettings.reopen_on_reply(kind)
                   when Support::InboundEmailSettings::REOPEN_ALWAYS then ticket.resolved? || ticket.closed?
                   when Support::InboundEmailSettings::REOPEN_RESOLVED_ONLY then ticket.resolved?
                   else false
                   end

          Services::TicketService.reopen(ticket, actor: actor) if reopen
        end

        # Sanitize inbound HTML down to ALLOWED_TAGS.
        def sanitize_html(html)
          return html if html.blank?

          # Use Rails' built-in sanitizer if available
          if defined?(ActionView::Base)
            # An instance since Rails 7.1, a class before.
            sanitizer = ActionView::Base.safe_list_sanitizer
            sanitizer = sanitizer.new if sanitizer.is_a?(Class)
            sanitizer.sanitize(
              html,
              tags: ALLOWED_TAGS,
              attributes: %w[href src alt title class style id]
            )
          else
            # Fallback: strip all tags except allowed
            clean = html.dup
            # Remove script tags and their content
            clean.gsub!(%r{<script\b[^>]*>.*?</script>}mi, '')
            # Remove event handlers
            clean.gsub!(/\s+on\w+\s*=\s*["'][^"']*["']/i, '')
            clean.gsub!(/\s+on\w+\s*=\s*\S+/i, '')
            # Remove javascript: protocol
            clean.gsub!(/\b(href|src|action)\s*=\s*["']?\s*javascript\s*:/i, '\1="')
            # Remove dangerous data: URLs
            clean.gsub!(%r{\b(href|src|action)\s*=\s*["']?\s*data\s*:(?!image/)}i, '\1="')
            clean
          end
        end

        private

        def handle(message, inbound_email, retry_later:)
          # A reply sent to a staff member's own Reply-To (agent reply by
          # email). Handled completely here: it either posts on the ticket as
          # that staff member or is rejected, and never opens a ticket.
          agent_address = agent_reply_address(message)
          if agent_address
            return AgentEmailReplyService.process(message, agent_address, inbound_email, retry_later: retry_later)
          end

          # On the connection of the inbound email, so the ticket and the mark
          # on its record are saved together.
          Escalated::ApplicationRecord.transaction do
            next unless inbound_email.lock_unprocessed!

            ticket, reply = resolve_and_process(message, retry_later: retry_later)
            inbound_email.mark_processed!(ticket: ticket, reply: reply)
          end
        end

        # Drop the record of a message that will be offered again. Where even
        # that fails it stays pending and is taken over once it is old.
        def forget(record)
          Escalated::InboundEmail.where(id: record.id, status: 'pending', ticket_id: nil).delete_all
        rescue StandardError => e
          Rails.logger.warn("[Escalated::InboundEmailService] Could not drop record #{record.id}: #{e.message}")
        end

        # Whether this call may process a message again whose record was left
        # pending: its worker most likely died before it was done.
        def take_over_abandoned?(record)
          return false unless record.pending? && record.ticket_id.nil?

          Escalated::InboundEmail.where(id: record.id, status: 'pending', ticket_id: nil)
                                 .where(updated_at: ...ABANDONED_AFTER.ago)
                                 .update_all(updated_at: Time.current) == 1
        end

        # Create the inbound email tracking record.
        def create_inbound_record(message, adapter_name)
          Escalated::InboundEmail.create!(
            message_id: message.message_id,
            from_email: message.from_email,
            from_name: message.from_name,
            to_email: message.to_email,
            subject: message.subject,
            body_text: message.body_text,
            body_html: sanitize_html(message.body_html),
            raw_headers: message.raw_headers_string,
            adapter: adapter_name,
            status: :pending
          )
        end

        # Determine whether this is a reply to an existing ticket or a new ticket,
        # then process accordingly.
        #
        # A thread match alone is not enough to post on a ticket: the sender
        # must also be the ticket's requester, and the reply is always posted
        # as that requester, never as an identity named by the unauthenticated
        # From header. Anything else becomes a new ticket, so no mail is lost.
        #
        # @return [Array(Ticket, Reply|nil)] the ticket and optional reply
        def resolve_and_process(message, retry_later:)
          ticket = find_existing_ticket(message)

          if ticket && requester_sender?(ticket, message)
            reply = add_reply_to_ticket(ticket, message, retry_later: retry_later)
            [ticket, reply]
          else
            if ticket
              Rails.logger.info(
                "[Escalated::InboundEmailService] Message matched ticket #{ticket.reference} " \
                'but not its requester; opening a new ticket'
              )
            end

            [create_new_ticket(message, retry_later: retry_later), nil]
          end
        end

        # Search for an existing ticket.
        #
        # With an inbound secret configured, outbound mail carries the signed
        # Reply-To address (reply+{id}.{hmac8}@domain) and only that address
        # links mail to a ticket: Message-IDs and subject references are
        # guessable. Without a secret the unsigned chain is used:
        # 1. In-Reply-To / References carrying our canonical Message-ID
        # 2. Subject line reference tag (e.g., [ESC-2602-ABC123])
        # 3. In-Reply-To / References matching a previous inbound email
        #
        # @return [Escalated::Ticket, nil]
        def find_existing_ticket(message)
          secret = Escalated.configuration.email_inbound_secret.to_s
          unless secret.empty?
            ticket_id = Escalated::Mail::MessageIdUtil.verify_reply_to(message.to_email.to_s.strip, secret)
            return ticket_id && Escalated::Ticket.find_by(id: ticket_id)
          end

          # Strategy 1: canonical Message-ID in In-Reply-To / References
          header_message_ids(message).each do |raw|
            ticket_id = Escalated::Mail::MessageIdUtil.parse_ticket_id_from_message_id(raw)
            ticket = ticket_id && Escalated::Ticket.find_by(id: ticket_id)
            return ticket if ticket
          end

          # Strategy 2: Look for ticket reference in subject
          reference = message.ticket_reference
          if reference.present?
            ticket = Escalated::Ticket.find_by(reference: reference)
            return ticket if ticket
          end

          # Strategy 3: Look up by In-Reply-To / References matching a previous inbound email
          header_message_ids(message).each do |raw|
            previous = Escalated::InboundEmail.find_by(message_id: raw)
            return previous.ticket if previous&.ticket
          end

          nil
        end

        def header_message_ids(message)
          ([message.in_reply_to] + Array(message.references).reverse).compact_blank
        end

        # Whether the sender is the ticket's requester: the guest email, or the
        # requester's email, compared case-insensitively.
        def requester_sender?(ticket, message)
          sender = normalize_email(message.from_email)
          return false if sender.empty?

          return true if ticket.guest_email.present? && normalize_email(ticket.guest_email) == sender

          requester = ticket.requester
          requester.respond_to?(:email) && normalize_email(requester.email) == sender
        end

        def normalize_email(email)
          email.to_s.strip.downcase
        end

        # Add a reply to an existing ticket as its requester (nil for a guest
        # ticket), and reopen a resolved or closed ticket as
        # reopen_on_reply[:requester] says (default: always, as before).
        #
        # @return [Escalated::Reply]
        def add_reply_to_ticket(ticket, message, retry_later:)
          author = ticket.requester
          body = get_sanitized_body(message,
                                    strip_quotes: Support::InboundEmailSettings.strip_quoted_requester_replies?)

          body = "(empty reply from #{message.from_email})" if body.blank?

          reply = Services::TicketService.reply(ticket, {
                                                  body: body,
                                                  author: author,
                                                  is_internal: false,
                                                  is_system: false
                                                })

          store_attachments(reply, message.attachments, retry_later: retry_later)
          reopen_after_reply(ticket, :requester, author)

          Rails.logger.info(
            "[Escalated::InboundEmailService] Added reply to ticket #{ticket.reference} from #{message.from_email}"
          )

          reply
        end

        # Create a new ticket from the inbound email.
        # Look up the user by email; if not found, create as guest ticket.
        #
        # @return [Escalated::Ticket]
        def create_new_ticket(message, retry_later:)
          user = find_user_by_email(message.from_email, retry_later: retry_later)
          subject = message.clean_subject.presence || message.subject
          description = get_sanitized_body(message)

          description = '(no content)' if description.blank?

          if user
            # Authenticated user ticket
            ticket = Services::TicketService.create(
              subject: subject,
              description: description,
              priority: Escalated.configuration.default_priority,
              requester: user,
              metadata: { channel: 'email', original_message_id: message.message_id }
            )
          else
            # Guest ticket — apply the admin-configured guest policy
            # (same branching as WidgetController#create_ticket). See
            # app/controllers/escalated/widget_controller.rb for the
            # reference impl.
            guest_token = SecureRandom.hex(32)

            attrs = {
              guest_name: message.from_name.presence || message.from_email.presence,
              guest_email: message.from_email.presence,
              guest_token: guest_token,
              subject: subject,
              description: description,
              priority: Escalated.configuration.default_priority,
              metadata: { channel: 'email', original_message_id: message.message_id }
            }

            mode = Escalated::EscalatedSetting.get('guest_policy_mode').presence || 'unassigned'
            # The shared account must not stand in for a sender nobody
            # identified: it would then be sent that customer's mail.
            if mode == 'guest_user' && message.from_email.present?
              guest_user_id = Escalated::EscalatedSetting.get('guest_policy_user_id')
              if guest_user_id.present?
                attrs[:requester_type] = Escalated.configuration.user_class
                attrs[:requester_id] = guest_user_id
              else
                attrs[:requester] = nil
              end
            else
              attrs[:requester] = nil
            end

            ticket = Escalated::Ticket.create!(attrs)

            # Dispatch notifications manually since we bypassed TicketService.create
            NotificationService.after_commit { NotificationService.dispatch(:ticket_created, ticket: ticket) }
          end

          store_attachments(ticket, message.attachments, retry_later: retry_later)

          Rails.logger.info(
            "[Escalated::InboundEmailService] Created ticket #{ticket.reference} from #{message.from_email}" \
            "#{' (guest)' unless user}"
          )

          ticket
        end

        # Save the mail's files on the ticket or reply within the upload
        # limits: max_attachments in all, max_attachment_size_kb each, the
        # AttachmentService content types, and never BLOCKED_EXTENSIONS. A file
        # outside them is skipped and logged; the message is still kept.
        def store_attachments(attachable, attachments, retry_later:)
          room = Escalated.configuration.max_attachments.to_i - attachable.attachments.count

          Array(attachments).each do |file|
            file = file.to_h.transform_keys(&:to_sym)
            filename = File.basename(file[:filename].to_s.tr('\\', '/')).presence || 'attachment'
            data = file[:data].to_s.b
            # "text/plain; charset=utf-8" is checked and saved as text/plain.
            content_type = file[:content_type].to_s.split(';').first.to_s.strip.downcase
            problem = room <= 0 ? 'the attachment limit was reached' : attachment_problem(filename, content_type, data)
            if problem
              Rails.logger.info("[Escalated::InboundEmailService] Skipped attachment #{filename}: #{problem}")
              next
            end

            store_attachment(attachable, data, filename, content_type, retry_later: retry_later)
            room -= 1
          end
        end

        def attachment_problem(filename, content_type, data)
          max_bytes = Escalated.configuration.max_attachment_size_kb.to_i * 1024
          extension = File.extname(filename).delete_prefix('.').downcase

          if data.empty?
            'it is empty'
          elsif data.bytesize > max_bytes
            "it is larger than #{Escalated.configuration.max_attachment_size_kb} KB"
          elsif BLOCKED_EXTENSIONS.include?(extension)
            "the .#{extension} type is blocked"
          elsif AttachmentService::ALLOWED_CONTENT_TYPES.exclude?(content_type)
            "the #{content_type.inspect} content type is not allowed"
          end
        end

        # In a savepoint, so a file that fails to store cannot undo the ticket.
        def store_attachment(attachable, data, filename, content_type, retry_later:)
          Escalated::ApplicationRecord.transaction(requires_new: true) do
            AttachmentService.store_content(attachable, data, filename: filename, content_type: content_type)
          end
        rescue StandardError => e
          raise if retry_later && database_error?(e)

          Rails.logger.warn(
            "[Escalated::InboundEmailService] Could not store attachment #{filename}: #{e.class}: #{e.message}"
          )
        end

        # The body to save, preferring plain text; HTML is sanitized. With
        # strip_quotes, quoted history is cut first (Mail::QuotedReply).
        def get_sanitized_body(message, strip_quotes: false)
          if message.body_text.present?
            strip_quotes ? Mail::QuotedReply.strip_text(message.body_text) : message.body_text
          elsif message.body_html.present?
            html = strip_quotes ? Mail::QuotedReply.strip_html(message.body_html) : message.body_html
            sanitize_html(html) || ''
          else
            ''
          end
        end

        # Reserve old agent addresses even after the host turns off replies.
        def agent_reply_address(message)
          message.recipient_addresses.find { |address| Mail::MessageIdUtil.agent_reply_to?(address) }
        end

        # Look up a user in the host application by email.
        #
        # @param email [String]
        # @return [User, nil]
        def find_user_by_email(email, retry_later:)
          return nil if email.blank?

          user_class = Escalated.configuration.user_model
          user_class.find_by(email: email.downcase.strip) if user_class.respond_to?(:find_by)
        rescue StandardError => e
          raise if retry_later && database_error?(e)

          Rails.logger.warn(
            "[Escalated::InboundEmailService] Failed to look up user by email: #{e.message}"
          )
          nil
        end
      end
    end
  end
end
