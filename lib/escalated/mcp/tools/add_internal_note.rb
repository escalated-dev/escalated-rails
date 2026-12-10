# frozen_string_literal: true

module Escalated
  module Mcp
    module Tools
      # An internal note, as the agent, through the same service as the agent UI.
      class AddInternalNote < Tool
        def name = 'add_internal_note'
        def title = 'Add an internal note'

        def description
          'Add an internal note to a ticket, as you. Internal notes are seen by agents only, never by the ' \
            'customer. Use this for summaries, findings and draft replies for a person to review.'
        end

        def properties
          { reference: REFERENCE, body: { type: 'string', description: 'The note text (plain text).' } }
        end

        def required = %w[reference body]

        def rules
          {
            reference: { type: :string, required: true, max: 255 },
            body: { type: :string, required: true, max: 65_535 }
          }
        end

        def annotations
          { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false }
        end

        def permissions_for(_arguments) = %w[reply.create_internal]

        def handle(arguments, user)
          ticket = find_ticket(arguments['reference'], user)
          authorize!(:note?, ticket, user, "You may not add notes to ticket #{ticket.reference}.")

          note = ReplySource.tag('mcp') do
            Escalated::Services::TicketService.reply(ticket,
                                                     { body: arguments['body'], author: user, is_internal: true })
          end

          {
            reference: ticket.reference,
            note: TicketPresenter.message(ticket, note),
            message: "Internal note added to #{ticket.reference}."
          }
        end
      end
    end
  end
end
