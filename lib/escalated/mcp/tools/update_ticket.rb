# frozen_string_literal: true

module Escalated
  module Mcp
    module Tools
      # Status, priority and "assign to me", through the same services as the
      # agent UI. Off when the admin turns off mcp_allow_ticket_updates.
      class UpdateTicket < Tool
        CLOSING_STATUSES = Escalated::Support::RoutePermissions::CLOSING_STATUSES

        def name = 'update_ticket'
        def title = 'Update a ticket'

        def description
          "Change a ticket's status or priority, or assign it to yourself. Give at least one of status, priority " \
            'or assign_to_me.'
        end

        def properties
          {
            reference: REFERENCE,
            status: { type: 'string', enum: statuses, description: 'The new status.' },
            priority: { type: 'string', enum: priorities, description: 'The new priority.' },
            assign_to_me: { type: 'boolean', description: 'true assigns the ticket to you.' }
          }
        end

        def required = %w[reference]

        def rules
          {
            reference: { type: :string, required: true, max: 255 },
            status: { type: :string, in: statuses },
            priority: { type: :string, in: priorities },
            assign_to_me: { type: :boolean }
          }
        end

        def annotations
          { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false }
        end

        def enabled? = Settings.allow_ticket_updates?

        def disabled_message
          'Changing tickets from an AI assistant is turned off by your Escalated admin. Use add_internal_note ' \
            'to suggest the change, and a person can make it from the ticket page.'
        end

        def permissions_for(arguments)
          status = arguments['status'] || arguments[:status]
          priority = arguments['priority'] || arguments[:priority]
          required = []
          required << 'ticket.edit' if status || priority
          required << 'ticket.close' if CLOSING_STATUSES.include?(status)
          required << 'ticket.assign' if arguments['assign_to_me'] || arguments[:assign_to_me]
          required
        end

        # Listed to an agent who may change tickets or take them.
        def visible_with?(granted)
          granted.include?('ticket.edit') || granted.include?('ticket.assign')
        end

        def handle(arguments, user)
          status = arguments['status']
          priority = arguments['priority']
          assign = arguments['assign_to_me'] == true
          unless status || priority || assign
            raise ToolError, 'Nothing to change: give status, priority or assign_to_me.'
          end

          ticket = find_ticket(arguments['reference'], user)
          authorize!(:update?, ticket, user, "You may not change ticket #{ticket.reference}.") if status || priority
          authorize!(:status?, ticket, user, "You may not change ticket #{ticket.reference}.") if status
          authorize!(:priority?, ticket, user, "You may not change ticket #{ticket.reference}.") if priority
          if CLOSING_STATUSES.include?(status)
            authorize!(:close?, ticket, user, "You may not close ticket #{ticket.reference}.")
            authorize!(:reopen?, ticket, user, "You may not reopen ticket #{ticket.reference}.") if status == 'reopened'
          end
          authorize!(:assign?, ticket, user, "You may not assign ticket #{ticket.reference}.") if assign

          changes = apply(ticket, user, status, priority, assign)
          ticket = Escalated::Ticket.find(ticket.id)

          {
            ticket: TicketPresenter.summary(ticket),
            changes: changes,
            message: if changes.empty?
                       "#{ticket.reference} already had those values; nothing changed."
                     else
                       "#{ticket.reference}: #{changes.join(', ')}."
                     end
          }
        end

        private

        def apply(ticket, user, status, priority, assign)
          changes = []
          if status && ticket.status.to_s != status
            Escalated::Services::TicketService.transition_status(ticket, status, actor: user)
            changes << "status set to #{status}"
          end
          if priority && ticket.priority.to_s != priority
            Escalated::Services::TicketService.change_priority(ticket, priority, actor: user)
            changes << "priority set to #{priority}"
          end
          if assign && ticket.assigned_to.to_s != user.id.to_s
            Escalated::Services::AssignmentService.assign(ticket, user, actor: user)
            changes << 'assigned to you'
          end
          changes
        end

        def statuses = Escalated::Ticket.statuses.keys
        def priorities = Escalated::Ticket.priorities.keys
      end
    end
  end
end
