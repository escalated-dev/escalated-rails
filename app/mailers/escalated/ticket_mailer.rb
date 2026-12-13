# frozen_string_literal: true

require 'escalated/mail/message_id_util'

module Escalated
  class TicketMailer < ApplicationMailer
    class << self
      # SLA breach mail. While agent reply addresses are on, one message per
      # recipient, so each staff member gets a Reply-To of their own; else one
      # message to all of them, as before.
      def deliver_sla_breach(ticket)
        deliver_per_recipient(:sla_breach, ticket, sla_breach_recipients(ticket))
      end

      # Escalation mail, split per recipient like deliver_sla_breach.
      def deliver_ticket_escalated(ticket, rule)
        deliver_per_recipient(:ticket_escalated, ticket, ticket_escalated_recipients(ticket, rule), rule)
      end

      # The assignee (a user) and the department's address.
      def sla_breach_recipients(ticket)
        [ticket.assignee, ticket.department&.email]
      end

      # The rule's notification_recipients (addresses), the assignee (a user)
      # and the department's address.
      def ticket_escalated_recipients(ticket, rule)
        [*Array(rule.actions['notification_recipients']), ticket.assignee, ticket.department&.email]
      end

      private

      def deliver_per_recipient(action, ticket, recipients, *args)
        return public_send(action, ticket, *args).deliver_later unless agent_reply_addresses?

        seen = {}
        recipients.each do |recipient|
          next if recipient.nil?
          next if recipient.respond_to?(:email) && !TicketAccess.allowed?(recipient, ticket)

          address = (recipient.respond_to?(:email) ? recipient.email : recipient).to_s.strip.downcase
          next if address.empty? || seen[address]

          seen[address] = true
          public_send(action, ticket, *args, recipient).deliver_later
        end
      end

      def agent_reply_addresses?
        Escalated::Support::InboundEmailSettings.agent_reply_addresses?
      end
    end

    def new_ticket(ticket)
      return unless recipient_email(ticket.requester, ticket)

      @ticket = ticket
      @requester = ticket.requester
      load_branding

      headers['Message-ID'] = ticket_message_id(ticket)
      apply_signed_reply_to(ticket, @requester)

      mail(
        to: recipient_email(@requester, ticket),
        subject: I18n.t('escalated.mailer.new_ticket', reference: ticket.reference, subject: ticket.subject)
      )
    end

    def reply_received(ticket, reply, recipient_user = nil)
      # Internal notes are never emailed to anyone.
      return if reply.respond_to?(:is_internal) && reply.is_internal

      @ticket = ticket
      @reply = reply
      load_branding

      # Notify the requester if an agent replied, or notify the assignee if the customer replied
      recipient_user ||= reply.author == ticket.requester ? ticket.assignee : ticket.requester
      recipient = recipient_email(recipient_user, ticket)

      return unless recipient

      # Own Message-ID includes the reply id so clients can deduplicate
      # across send/receive legs.
      headers['Message-ID'] = reply_message_id(ticket, reply)
      set_threading_headers(ticket)
      apply_signed_reply_to(ticket, recipient_user)

      mail(
        to: recipient,
        subject: I18n.t('escalated.mailer.reply', reference: ticket.reference, subject: ticket.subject)
      )
    end

    def ticket_assigned(ticket, recipient = ticket.assignee)
      @ticket = ticket
      @assignee = ticket.assignee
      load_branding

      address = recipient_email(recipient, ticket)
      return unless address

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket, recipient)

      mail(
        to: address,
        subject: I18n.t('escalated.mailer.assigned', reference: ticket.reference, subject: ticket.subject)
      )
    end

    def status_changed(ticket, recipient = ticket.requester)
      address = recipient_email(recipient, ticket)
      return unless address

      @ticket = ticket
      load_branding

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket, recipient)

      mail(
        to: address,
        subject: I18n.t('escalated.mailer.status_updated', reference: ticket.reference, status: ticket.status.humanize)
      )
    end

    # With a recipient (a user or an address), mail only them; without one,
    # everyone in sla_breach_recipients in one message (see deliver_sla_breach).
    def sla_breach(ticket, recipient = nil)
      @ticket = ticket
      load_branding

      recipients = recipient.nil? ? self.class.sla_breach_recipients(ticket) : [recipient]
      recipients = recipients.filter_map { |entry| recipient_address(entry, ticket) }

      return if recipients.empty?

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket, recipient)

      mail(
        to: recipients.uniq,
        subject: I18n.t('escalated.mailer.sla_breach', reference: ticket.reference, subject: ticket.subject)
      )
    end

    # With a recipient (a user or an address), mail only them; without one,
    # everyone in ticket_escalated_recipients in one message (see
    # deliver_ticket_escalated).
    def ticket_escalated(ticket, rule, recipient = nil)
      @ticket = ticket
      @rule = rule
      load_branding

      recipients = recipient.nil? ? self.class.ticket_escalated_recipients(ticket, rule) : [recipient]
      recipients = recipients.filter_map { |entry| recipient_address(entry, ticket) }

      return if recipients.empty?

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket, recipient)

      mail(
        to: recipients.uniq,
        subject: I18n.t('escalated.mailer.escalated', reference: ticket.reference, subject: ticket.subject)
      )
    end

    def ticket_resolved(ticket)
      return unless recipient_email(ticket.requester, ticket)

      @ticket = ticket
      load_branding

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket, ticket.requester)

      mail(
        to: recipient_email(ticket.requester, ticket),
        subject: I18n.t('escalated.mailer.resolved', reference: ticket.reference, subject: ticket.subject)
      )
    end

    # Tells a staff member that their emailed reply did not post, and why
    # (agent reply by email). Sent only to the address stored on their
    # account, never to the From address of the rejected message, and marked
    # auto-generated so an out-of-office responder does not answer it. It
    # carries no signed Reply-To, so replying to it cannot post on a ticket.
    def agent_reply_rejected(email, reference, reason, ticket_url = nil)
      @reference = reference
      @reason = I18n.t("escalated.mailer.agent_reply_rejected.reasons.#{reason}")
      @ticket_url = ticket_url
      load_branding

      headers['Auto-Submitted'] = 'auto-generated'

      mail(
        to: email,
        subject: I18n.t('escalated.mailer.agent_reply_rejected.subject', reference: reference)
      )
    end

    private

    def recipient_email(user, ticket)
      return nil unless user && TicketAccess.allowed?(user, ticket)

      user.email
    end

    # A user's address (when they may see the ticket), or an address as given.
    def recipient_address(recipient, ticket)
      recipient.respond_to?(:email) ? recipient_email(recipient, ticket) : recipient
    end

    # RFC 5322 Message-ID for the ticket root (the thread anchor).
    def ticket_message_id(ticket)
      Escalated::Mail::MessageIdUtil.build_message_id(ticket.id, nil, mail_domain)
    end

    # RFC 5322 Message-ID for a specific reply, referencing the root.
    def reply_message_id(ticket, reply)
      Escalated::Mail::MessageIdUtil.build_message_id(ticket.id, reply.id, mail_domain)
    end

    def set_threading_headers(ticket)
      original_message_id = ticket_message_id(ticket)
      headers['In-Reply-To'] = original_message_id
      headers['References'] = original_message_id
    end

    # Signed Reply-To so the inbound provider webhook can verify
    # ticket identity even when clients strip the Message-ID chain.
    # Skipped when email_inbound_secret is blank.
    #
    # While agent replies by email are on, a staff recipient who is not the
    # ticket's requester gets a Reply-To bound to them
    # (MessageIdUtil.build_agent_reply_to), and their copy says they can
    # answer by replying. Everyone else, and everyone while the option is
    # off, gets the ticket's Reply-To.
    def apply_signed_reply_to(ticket, recipient = nil)
      secret = Escalated.configuration.email_inbound_secret.to_s
      return if secret.empty?

      agent_address = agent_reply_address(ticket, recipient, secret)
      @agent_reply_hint = !agent_address.nil?
      headers['Reply-To'] = agent_address ||
                            Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, mail_domain)
    end

    def agent_reply_address(ticket, recipient, secret)
      return nil unless recipient.respond_to?(:id) && recipient.respond_to?(:email)
      return nil unless Escalated::Support::InboundEmailSettings.agent_replies_enabled?
      return nil if requester?(ticket, recipient) || !staff?(recipient)

      Escalated::Mail::MessageIdUtil.build_agent_reply_to(ticket.id, recipient.id, secret, mail_domain)
    end

    def requester?(ticket, user)
      ticket.requester_type.to_s == user.class.polymorphic_name && ticket.requester_id.to_s == user.id.to_s
    end

    def staff?(user)
      (user.respond_to?(:escalated_agent?) && user.escalated_agent?) ||
        (user.respond_to?(:escalated_admin?) && user.escalated_admin?)
    end

    def mail_domain
      configured = Escalated.configuration.email_domain.to_s
      return configured unless configured.empty?

      sender_domain.presence || 'escalated.localhost'
    end

    # The domain of mailer_from, which may carry a display name
    # ("Support <help@example.com>") that a plain split on '@' would keep.
    def sender_domain
      ::Mail::Address.new(Escalated.configuration.mailer_from.to_s).domain
    rescue ::Mail::Field::ParseError
      nil
    end

    def load_branding
      # The "reply above this line" marker, only while something cuts at it.
      @reply_marker = Escalated::Support::InboundEmailSettings.reply_marker_enabled?
      @email_logo_url = Escalated::EscalatedSetting.get('email_logo_url')
      @email_accent_color = Escalated::EscalatedSetting.get('email_accent_color', '#4F46E5')
      @email_footer_text = Escalated::EscalatedSetting.get('email_footer_text')
    end
  end
end
