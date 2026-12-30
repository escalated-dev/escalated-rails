# frozen_string_literal: true

module Escalated
  module Services
    class MacroService
      class << self
        # Apply a macro for the user. Every action is checked first against the
        # ticket as it is now, so a macro with one they may not take, or an
        # assignee who cannot take the ticket, changes nothing.
        #
        # The actions are not one transaction: each sends its mail and webhooks
        # at once, and a rollback could not take those back. The assignee is
        # checked again when assigned, so if a workflow set off by an earlier
        # action moves the ticket out of their reach, the assignment is refused
        # and the earlier actions stand.
        def apply(macro, ticket, actor:)
          actions = ordered_actions(macro)
          authorize!(actions, ticket, actor)

          actions.each do |type, value|
            case type
            when 'status'
              TicketService.transition_status(ticket, value, actor: actor)
            when 'priority'
              TicketService.change_priority(ticket, value, actor: actor)
            when 'assign'
              agent = Escalated.configuration.user_model.find(value)
              AssignmentService.assign(ticket, agent, actor: actor)
            when 'tags'
              tag_ids = Array(value)
              TicketService.add_tags(ticket, tag_ids, actor: actor)
            when 'department'
              department = Escalated::Department.find(value)
              TicketService.change_department(ticket, department, actor: actor)
            when 'reply'
              TicketService.reply(ticket, {
                                    body: value.to_s,
                                    author: actor,
                                    is_internal: false
                                  })
            when 'note'
              TicketService.reply(ticket, {
                                    body: value.to_s,
                                    author: actor,
                                    is_internal: true
                                  })
            end

            ticket.reload
          end

          ticket
        end

        private

        # [type, value] pairs as written, except that department changes come
        # before the first assignment, so nobody is assigned the ticket in a
        # department they were not checked against. An assignment sets a status,
        # so it keeps its place among the status changes.
        def ordered_actions(macro)
          actions = (macro.actions || []).map do |action|
            action = action.with_indifferent_access if action.respond_to?(:with_indifferent_access)
            [action['type'].to_s, action['value']]
          end
          first = actions.index { |type, _| type == 'assign' }
          return actions unless first

          departments, others = actions[first..].partition { |type, _| type == 'department' }
          actions[0...first] + departments + others
        end

        def authorize!(actions, ticket, actor)
          if Support::AccessFeatures.roles_permissions?
            required = actions.flat_map { |type, value| Support::RoutePermissions.for_macro_action(type, value) }
            missing = required - AccessControl.permission_slugs(actor.id)
            if missing.any?
              raise AccessControl::PermissionDenied, "You do not have the required permission: #{missing.first}"
            end
          end

          # The ticket as the actions before the assignment leave it.
          projected = ticket.reload.dup
          actions.each do |type, value|
            case type
            when 'department' then projected.department_id = value
            when 'assign'
              AssignmentService.ensure_assignable!(projected, Escalated.configuration.user_model.find(value))
            end
          end
        end
      end
    end
  end
end
