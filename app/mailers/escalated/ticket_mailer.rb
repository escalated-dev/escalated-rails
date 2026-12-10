# frozen_string_literal: true

require 'escalated/mail/message_id_util'

module Escalated
  class TicketMailer < ApplicationMailer
    def new_ticket(ticket)
      return unless recipient_email(ticket.requester, ticket)

      @ticket = ticket
      @requester = ticket.requester
      load_branding

      headers['Message-ID'] = ticket_message_id(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: recipient_email(@requester, ticket),
        subject: I18n.t('escalated.mailer.new_ticket', reference: ticket.reference, subject: ticket.subject)
      )
    end

    # With a recipient (a user, e.g. a follower), mail only them. Without one,
    # the requester if staff replied, or the assignee if the requester did.
    # An internal note is never emailed to anyone, as in escalated-laravel.
    def reply_received(ticket, reply, recipient = nil)
      return if reply.respond_to?(:is_internal) && reply.is_internal

      @ticket = ticket
      @reply = reply
      load_branding

      recipient ||= reply.author == ticket.requester ? ticket.assignee : ticket.requester
      address = recipient_email(recipient, ticket)

      return unless address

      # Own Message-ID includes the reply id so clients can deduplicate
      # across send/receive legs.
      headers['Message-ID'] = reply_message_id(ticket, reply)
      set_threading_headers(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: address,
        subject: I18n.t('escalated.mailer.reply', reference: ticket.reference, subject: ticket.subject)
      )
    end

    # With a recipient (a user, e.g. a follower), mail only them; without
    # one, the assignee.
    def ticket_assigned(ticket, recipient = nil)
      @ticket = ticket
      @assignee = ticket.assignee
      load_branding

      recipient ||= @assignee
      return unless recipient_email(recipient, ticket)

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: recipient_email(recipient, ticket),
        subject: I18n.t('escalated.mailer.assigned', reference: ticket.reference, subject: ticket.subject)
      )
    end

    # With a recipient (a user, e.g. a follower), mail only them; without
    # one, the requester.
    def status_changed(ticket, recipient = nil)
      recipient ||= ticket.requester
      return unless recipient_email(recipient, ticket)

      @ticket = ticket
      load_branding

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: recipient_email(recipient, ticket),
        subject: I18n.t('escalated.mailer.status_updated', reference: ticket.reference, status: ticket.status.humanize)
      )
    end

    def sla_breach(ticket)
      @ticket = ticket
      load_branding

      recipients = []
      recipients << recipient_email(ticket.assignee, ticket) if recipient_email(ticket.assignee, ticket)
      recipients << ticket.department&.email if ticket.department&.email

      return if recipients.empty?

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: recipients.compact.uniq,
        subject: I18n.t('escalated.mailer.sla_breach', reference: ticket.reference, subject: ticket.subject)
      )
    end

    def ticket_escalated(ticket, rule)
      @ticket = ticket
      @rule = rule
      load_branding

      recipients = Array(rule.actions['notification_recipients'])
      recipients << recipient_email(ticket.assignee, ticket) if ticket.assignee
      recipients << ticket.department&.email if ticket.department

      return if recipients.compact.empty?

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: recipients.compact.uniq,
        subject: I18n.t('escalated.mailer.escalated', reference: ticket.reference, subject: ticket.subject)
      )
    end

    def ticket_resolved(ticket)
      return unless recipient_email(ticket.requester, ticket)

      @ticket = ticket
      load_branding

      set_threading_headers(ticket)
      apply_signed_reply_to(ticket)

      mail(
        to: recipient_email(ticket.requester, ticket),
        subject: I18n.t('escalated.mailer.resolved', reference: ticket.reference, subject: ticket.subject)
      )
    end

    private

    def recipient_email(user, ticket)
      return nil unless user && TicketAccess.allowed?(user, ticket)

      user.email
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
    def apply_signed_reply_to(ticket)
      secret = Escalated.configuration.email_inbound_secret.to_s
      return if secret.empty?

      headers['Reply-To'] = Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, mail_domain)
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
      @email_logo_url = Escalated::EscalatedSetting.get('email_logo_url')
      @email_accent_color = Escalated::EscalatedSetting.get('email_accent_color', '#4F46E5')
      @email_footer_text = Escalated::EscalatedSetting.get('email_footer_text')
    end
  end
end
