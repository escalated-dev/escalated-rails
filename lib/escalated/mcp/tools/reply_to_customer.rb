# frozen_string_literal: true

module Escalated
  module Mcp
    module Tools
      # A public reply the customer receives, as the agent. Off unless the
      # admin turns on mcp_allow_customer_replies.
      class ReplyToCustomer < Tool
        def name = 'reply_to_customer'
        def title = 'Reply to the customer'

        def description
          'Send a public reply on a ticket, as you. The customer receives it (usually by email), so only send ' \
            'text you have confirmed with the person you are helping.'
        end

        def properties
          {
            reference: REFERENCE,
            body: { type: 'string', description: 'The reply text the customer will receive (plain text).' }
          }
        end

        def required = %w[reference body]

        def rules
          {
            reference: { type: :string, required: true, max: 255 },
            body: { type: :string, required: true, max: 65_535 }
          }
        end

        def annotations
          { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true }
        end

        def enabled? = Settings.allow_customer_replies?

        def disabled_message
          'Replying to customers from an AI assistant is turned off by your Escalated admin. Use ' \
            'add_internal_note to leave the reply as an internal note, and a person can send it from the ticket page.'
        end

        def permissions_for(_arguments) = %w[reply.create]

        def handle(arguments, user)
          ticket = find_ticket(arguments['reference'], user)
          authorize!(:reply?, ticket, user, "You may not reply on ticket #{ticket.reference}.")

          reply = ReplySource.tag('mcp') do
            Escalated::Services::TicketService.reply(ticket,
                                                     { body: arguments['body'], author: user, is_internal: false })
          end

          { reference: ticket.reference, reply: TicketPresenter.message(ticket, reply),
            message: "Reply sent on #{ticket.reference}." }
        end
      end
    end
  end
end
