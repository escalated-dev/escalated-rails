# frozen_string_literal: true

require 'cgi'

module Escalated
  module Services
    # Agent reply by email (docs/agent-email-replies.md): posts a staff
    # member's reply, sent from their own mailbox to the Reply-To bound to
    # them (reply+{ticket_id}.a{user_id}.{mac}@domain), on the ticket as
    # them, or rejects it. InboundEmailService hands over every message sent
    # to such an address while the option is on; none of them opens a ticket.
    class AgentEmailReplyService
      # Why an agent's emailed reply was refused. Stored on the inbound email
      # (status "rejected", reason in error_message). The first two never send
      # a notice: the address was forged or names nobody, so there is no one
      # trustworthy to tell.
      REJECT_INVALID_ADDRESS = 'invalid_address'
      REJECT_UNKNOWN_USER = 'unknown_user'
      REJECT_TICKET_NOT_FOUND = 'ticket_not_found'
      REJECT_SENDER_MISMATCH = 'sender_mismatch'
      REJECT_NO_ACCESS = 'no_access'
      REJECT_DOMAIN_NOT_ALLOWED = 'domain_not_allowed'
      REJECT_NOT_AUTHENTICATED = 'not_authenticated'
      # Header-based sender results, but no trusted authserv-id configured.
      REJECT_AUTHENTICATION_NOT_CONFIGURED = 'authentication_not_configured'
      REJECT_EMPTY_BODY = 'empty_body'

      SILENT_REJECTIONS = [REJECT_INVALID_ADDRESS, REJECT_UNKNOWN_USER].freeze

      # Rejection notices one staff member can receive per hour.
      REJECTION_NOTICES_PER_HOUR = 3

      # First line that turns an agent's emailed reply into an internal note.
      NOTE_COMMAND = '#note'

      class << self
        # Post a staff member's emailed reply on the ticket, or reject it.
        #
        # An out-of-office or other automatic reply is ignored first (status
        # "ignored", no notice). Identity comes from the signed address alone.
        # Every one of these must hold, in this order, or the message is
        # rejected with the reason shown:
        #
        #   1. the address MAC verifies                  invalid_address (no notice)
        #   2. the user it names exists                  unknown_user (no notice)
        #   3. the ticket it names exists                ticket_not_found
        #   4. From equals the user's stored email       sender_mismatch
        #   5. the user is staff and may reply to the
        #      ticket (department / account scoping,
        #      roles and permissions when on)            no_access
        #   6. From's domain is allowed, when a list is
        #      set (agent_replies allowed_domains)       domain_not_allowed
        #   7. sender authentication passes, when
        #      require_authentication is on              not_authenticated, or
        #      (header results with no trusted
        #      authserv-id configured)                   authentication_not_configured
        #   8. text is left after cutting quoted history empty_body
        #
        # A first line of exactly "#note" makes it an internal note.
        def process(message, address, inbound_email, retry_later: false)
          if message.auto_reply?
            inbound_email.mark_ignored!('auto_reply')
            log(:info, "Ignored an automatic reply to an agent address (inbound email #{inbound_email.id})")
            return
          end

          secret = Escalated.configuration.email_inbound_secret.to_s
          verified = Mail::MessageIdUtil.verify_agent_reply_to(address, secret)
          unless verified && Support::InboundEmailSettings.agent_reply_addresses?
            return reject_agent_reply(inbound_email, REJECT_INVALID_ADDRESS)
          end

          ticket_id, user_id = verified
          agent = find_user_by_id(user_id, retry_later: retry_later)
          return reject_agent_reply(inbound_email, REJECT_UNKNOWN_USER, ticket_id: ticket_id) unless agent

          ticket = Escalated::Ticket.find_by(id: ticket_id)
          unless ticket
            return reject_agent_reply(inbound_email, REJECT_TICKET_NOT_FOUND, agent: agent, ticket_id: ticket_id)
          end

          reason = agent_reply_check(message, agent, ticket)
          return reject_agent_reply(inbound_email, reason, agent: agent, ticket: ticket) if reason

          body, note = agent_reply_body(message)
          if note && !Escalated::AccessControl.allows?(agent.id, 'reply.create_internal')
            return reject_agent_reply(inbound_email, REJECT_NO_ACCESS, agent: agent, ticket: ticket)
          end
          if plain_text(body).strip.empty?
            return reject_agent_reply(inbound_email, REJECT_EMPTY_BODY, agent: agent, ticket: ticket)
          end

          post_agent_reply(ticket, agent, body, note, inbound_email)
        rescue StandardError => e
          # The caller decides whether the message is tried again.
          raise if InboundEmailService.database_error?(e)

          log(:error, "Failed to process agent email reply: #{e.message}")
          inbound_email.mark_failed!(e.message)
        end

        private

        # Checks 4 to 7 of process: the rejection reason, or nil.
        def agent_reply_check(message, agent, ticket)
          stored_email = normalize_email(agent.respond_to?(:email) ? agent.email : nil)
          return REJECT_SENDER_MISMATCH if stored_email.empty? || normalize_email(message.from_email) != stored_email
          return REJECT_NO_ACCESS unless agent_may_reply?(agent, ticket)

          allowed_domains = Support::InboundEmailSettings.agent_replies_allowed_domains
          return REJECT_DOMAIN_NOT_ALLOWED if allowed_domains.any? && allowed_domains.exclude?(message.from_domain)
          return nil unless Support::InboundEmailSettings.agent_replies_require_authentication?

          case Mail::SenderAuthentication.evaluate(message.authentication, message.from_domain,
                                                   Support::InboundEmailSettings.trusted_authserv_ids)
          when Mail::SenderAuthentication::RESULT_PASS then nil
          when Mail::SenderAuthentication::RESULT_NOT_CONFIGURED then REJECT_AUTHENTICATION_NOT_CONFIGURED
          else REJECT_NOT_AUTHENTICATED
          end
        end

        # Still staff (the host's agent or admin check), allowed to see the
        # ticket (department visibility and account scoping, as the agent
        # screens apply them) and, while roles and permissions are on, holding
        # reply.create.
        def agent_may_reply?(agent, ticket)
          staff = (agent.respond_to?(:escalated_agent?) && agent.escalated_agent?) ||
                  (agent.respond_to?(:escalated_admin?) && agent.escalated_admin?)
          staff && Escalated::TicketPolicy.new(agent, ticket).reply? &&
            Escalated::AccessControl.allows?(agent.id, 'reply.create')
        end

        def post_agent_reply(ticket, agent, body, note, inbound_email)
          reply = nil
          Escalated::ApplicationRecord.transaction do
            next unless inbound_email.lock_unprocessed!

            # Through TicketService, so the customer is mailed exactly as for
            # a reply typed in the app. A note mails no customer.
            reply = Services::TicketService.reply(ticket, { body: body, author: agent, is_internal: note,
                                                            is_system: false })
            InboundEmailService.reopen_after_reply(ticket, :agent, agent) unless note
            inbound_email.mark_processed!(ticket: ticket, reply: reply)
          end
          return unless reply

          Rails.logger.info(
            "[Escalated::AgentEmailReplyService] Agent email reply posted on ticket #{ticket.reference} " \
            "(inbound email #{inbound_email.id}, reply #{reply.id}, internal note: #{note})"
          )
        rescue StandardError => e
          raise if InboundEmailService.database_error?(e)

          Rails.logger.error("[Escalated::AgentEmailReplyService] Failed to post agent email reply: #{e.message}")
          inbound_email.mark_failed!(e.message)
        end

        # The text to post for an agent's emailed reply, with quoted history
        # cut, and whether it is an internal note.
        def agent_reply_body(message)
          if message.body_text.present?
            extract_note_command(Mail::QuotedReply.strip_text(message.body_text, keep_whole_if_empty: false))
          elsif message.body_html.present?
            html = Mail::QuotedReply.strip_html(message.body_html, keep_whole_if_empty: false)
            html, note = extract_note_command_from_html(html)
            [InboundEmailService.sanitize_html(html).to_s, note]
          else
            ['', false]
          end
        end

        def extract_note_command(text)
          lines = text.split(/\r\n|\r|\n/, -1)
          index = lines.index { |line| !line.strip.empty? }
          return [text, false] if index.nil? || !lines[index].strip.casecmp?(NOTE_COMMAND)

          lines.delete_at(index)
          [lines.join("\n").strip, true]
        end

        def extract_note_command_from_html(html)
          _, note = extract_note_command(plain_text(html.gsub(%r{<br\s*/?>|</(p|div|li|h[1-6])>}i, "\n")))
          return [html, false] unless note

          [html.sub(%r{#{Regexp.escape(NOTE_COMMAND)}\s*(<br\s*/?>)?}i, ''), true]
        end

        def plain_text(html)
          CGI.unescapeHTML(html.to_s.gsub(/<[^>]*>/, ''))
        end

        # Mark an agent's emailed reply rejected, log it, and tell the staff
        # member at their stored address (rate-limited), unless the reason is
        # one that sends no notice or notices are turned off.
        def reject_agent_reply(inbound_email, reason, agent: nil, ticket: nil, ticket_id: nil)
          inbound_email.mark_rejected!(reason, ticket: ticket)
          Rails.logger.warn(
            "[Escalated::AgentEmailReplyService] Agent email reply rejected: #{reason} " \
            "(inbound email #{inbound_email.id}, ticket #{ticket&.id || ticket_id || '?'}, user #{agent&.id || '?'})"
          )
          notify_rejection(reason, agent, ticket, ticket_id)
        end

        # A notice that cannot be sent does not change the outcome.
        def notify_rejection(reason, agent, ticket, ticket_id)
          return if agent.nil? || SILENT_REJECTIONS.include?(reason)
          return unless Support::InboundEmailSettings.agent_replies_notify_on_rejection?

          stored_email = agent.respond_to?(:email) ? agent.email.to_s.strip : ''
          return if stored_email.empty?

          # A loop of rejections (a misconfigured forwarder, say) sends at most
          # a few notices an hour per person.
          unless rejection_notice_allowed?(agent)
            log(:info, "Agent email reply rejection notice rate-limited (user #{agent.id})")
            return
          end

          reference = ticket&.reference || "##{ticket_id || '?'}"
          url = ticket && reason != REJECT_NO_ACCESS ? agent_ticket_url(ticket) : nil
          Escalated::TicketMailer.agent_reply_rejected(stored_email, reference, reason, url).deliver_later
        rescue StandardError => e
          log(:error, "Failed to send agent reply rejection notice: #{e.message}")
        end

        def rejection_notice_allowed?(agent)
          key = "escalated:agent-reply-rejected:#{agent.class.polymorphic_name}:#{agent.id}"
          count = Rails.cache.increment(key, 1, expires_in: 1.hour)
          if count.nil?
            Rails.cache.write(key, 1, expires_in: 1.hour)
            count = 1
          end
          count <= REJECTION_NOTICES_PER_HOUR
        end

        def agent_ticket_url(ticket)
          base = Escalated.configuration.app_url.to_s.sub(%r{/+\z}, '')
          return nil if base.empty?

          "#{base}/#{Escalated.configuration.route_prefix}/agent/tickets/#{ticket.id}"
        end

        # The host user with exactly this id (an integer, UUID or ULID as
        # written in the address), or nil. The id is compared as written, so
        # an integer column's lenient casting ("7abc" -> 7) cannot match.
        def find_user_by_id(user_id, retry_later:)
          user = Escalated.configuration.user_model.find_by(id: user_id)
          user if user && user.id.to_s == user_id.to_s
        rescue StandardError => e
          raise if retry_later && InboundEmailService.database_error?(e)

          Rails.logger.warn("[Escalated::AgentEmailReplyService] Failed to look up user by id: #{e.message}")
          nil
        end

        def normalize_email(email)
          email.to_s.strip.downcase
        end

        def log(level, text)
          Rails.logger.public_send(level, "[Escalated::AgentEmailReplyService] #{text}")
        end
      end
    end
  end
end
