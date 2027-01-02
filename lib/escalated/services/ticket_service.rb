# frozen_string_literal: true

module Escalated
  module Services
    class TicketService
      class << self
        def create(params)
          params = resolve_contact_params(params)
          fire_hook('ticket_before_create', params)
          ticket = driver.create_ticket(params)
          announce_created(ticket)
          ticket
        end

        # Guest portal, widget and live-chat tickets. These need a real local
        # row (the guest token and the chat session point at it), so they are
        # written by the local driver even when the cloud driver is selected.
        # With `announce: false` the caller fires `announce_created` itself,
        # after its own transaction commits.
        def create_local(params, announce: true)
          params = resolve_contact_params(params)
          fire_hook('ticket_before_create', params)
          ticket = local_driver.create_ticket(params)
          announce_created(ticket) if announce
          ticket
        end

        # The new-ticket mail, the `ticket_created` event (workflows, webhooks,
        # follower notifications) and the broadcast.
        def announce_created(ticket)
          if Escalated.configuration.notification_channels.include?(:email) && !ticket.try(:is_live_chat)
            announce { Escalated::TicketMailer.new_ticket(ticket).deliver_later }
          end
          NotificationService.dispatch_after_commit(:ticket_created, ticket: ticket)
          at_event = NotificationService.snapshot(ticket)
          announce { Escalated::Broadcasting.ticket_created(at_event) }
        end

        def update(ticket, params, actor:)
          result = driver.update_ticket(ticket, params, actor: actor)
          Services::NotificationService.dispatch(:ticket_updated, ticket: result, actor: actor)
          Escalated::Broadcasting.ticket_updated(result)
          result
        end

        def transition_status(ticket, new_status, actor:, note: nil)
          old_status = ticket.status
          # The enum also takes its numbers; mail, events and dates go by the name.
          new_status = Escalated::Ticket.statuses.key(new_status) || new_status
          result = driver.transition_status(ticket, new_status, actor: actor, note: note)

          if Escalated.configuration.notification_channels.include?(:email)
            announce { Escalated::TicketMailer.status_changed(result).deliver_later }
            announce { Escalated::TicketMailer.ticket_resolved(result).deliver_later } if new_status.to_s == 'resolved'
          end
          NotificationService.dispatch_after_commit(:status_changed, ticket: result, status: new_status,
                                                                     old_status: old_status, actor: actor)
          at_event = NotificationService.snapshot(result)
          announce { Escalated::Broadcasting.ticket_status_changed(at_event, old_status, new_status) }

          result
        end

        # A block runs before the assignment, on the reloaded ticket and under
        # its row lock; it raises to refuse. The mail and events come after. A
        # ticket of the cloud driver has no row here.
        def assign(ticket, agent, actor:)
          result = if block_given? && ticket.is_a?(Escalated::Ticket)
                     ticket.with_lock do
                       yield
                       driver.assign_ticket(ticket, agent, actor: actor)
                     end
                   else
                     yield if block_given?
                     driver.assign_ticket(ticket, agent, actor: actor)
                   end

          # Assigning a ticket to yourself tells you nothing.
          self_assigned = actor && agent && actor.id.to_s == agent.id.to_s
          if !self_assigned && Escalated.configuration.notification_channels.include?(:email)
            Escalated::TicketMailer.ticket_assigned(result).deliver_later
          end

          Services::NotificationService.dispatch(:ticket_assigned, ticket: result, agent: agent, actor: actor)
          Escalated::Broadcasting.ticket_assigned(result, agent)

          result
        end

        def unassign(ticket, actor:)
          previous_agent_id = ticket.assigned_to
          result = driver.unassign_ticket(ticket, actor: actor)

          if previous_agent_id.present?
            Services::NotificationService.dispatch(:ticket_unassigned, ticket: result,
                                                                       previous_agent_id: previous_agent_id.to_s,
                                                                       actor: actor)
          end

          result
        end

        def reply(ticket, params)
          reply = driver.add_reply(ticket, params)

          if !params[:is_internal] && !ticket.try(:is_live_chat) &&
             Escalated.configuration.notification_channels.include?(:email)
            announce { Escalated::TicketMailer.reply_received(ticket, reply).deliver_later }
          end
          NotificationService.dispatch_after_commit(:reply_added, ticket: ticket, reply: reply)
          announce { Escalated::Broadcasting.reply_created(ticket, reply) }

          reply
        end

        def find(id)
          driver.get_ticket(id)
        end

        def list(filters = {})
          driver.list_tickets(filters)
        end

        def add_tags(ticket, tag_ids, actor:)
          before = ticket.tag_ids
          result = driver.add_tags(ticket, tag_ids, actor: actor)
          dispatch_tag_events(:tag_added, result, Escalated::Tag.where(id: Array(tag_ids)).where.not(id: before), actor)
          result
        end

        def remove_tags(ticket, tag_ids, actor:)
          removed = Escalated::Tag.where(id: Array(tag_ids) & ticket.tag_ids).to_a
          result = driver.remove_tags(ticket, tag_ids, actor: actor)
          dispatch_tag_events(:tag_removed, result, removed, actor)
          result
        end

        def change_department(ticket, department, actor:)
          old_department = ticket.department
          result = driver.change_department(ticket, department, actor: actor)

          Services::NotificationService.dispatch(:department_changed, ticket: result, department: department,
                                                                      old_department: old_department, actor: actor)

          result
        end

        def change_priority(ticket, new_priority, actor:)
          old_priority = ticket.priority
          result = driver.change_priority(ticket, new_priority, actor: actor)

          Services::NotificationService.dispatch(:priority_changed, ticket: result, priority: new_priority,
                                                                    old_priority: old_priority, actor: actor)

          result
        end

        def snooze_ticket(ticket, until_time, actor:)
          ticket.update!(
            status_before_snooze: Escalated::Ticket.statuses[ticket.status],
            snoozed_until: until_time,
            snoozed_by: actor.id
          )

          Services::NotificationService.dispatch(:ticket_snoozed, ticket: ticket)

          ticket
        end

        def unsnooze_ticket(ticket)
          previous_status = ticket.status_before_snooze
          ticket.update!(
            snoozed_until: nil,
            snoozed_by: nil,
            status_before_snooze: nil
          )

          if previous_status.present?
            status_key = Escalated::Ticket.statuses.key(previous_status)
            ticket.update!(status: status_key) if status_key
          end

          Services::NotificationService.dispatch(:ticket_unsnoozed, ticket: ticket)

          ticket
        end

        def split(ticket, reply, actor:)
          new_ticket = nil

          ActiveRecord::Base.transaction do
            new_ticket = driver.create_ticket(
              subject: "Split from #{ticket.reference}: #{reply.body.truncate(80)}",
              description: reply.body,
              requester: ticket.requester,
              priority: ticket.priority,
              department_id: ticket.department_id,
              tag_ids: ticket.tag_ids,
              metadata: (ticket.metadata || {}).merge('split_from' => ticket.reference)
            )

            # Link the new ticket to the original
            Escalated::TicketLink.create!(
              parent_ticket: ticket,
              child_ticket: new_ticket,
              link_type: 'parent_child'
            )

            # System note on original ticket
            Escalated::Reply.create!(
              ticket: ticket,
              body: "Reply was split into new ticket #{new_ticket.reference}.",
              is_internal: true,
              is_system: true,
              is_pinned: false
            )

            # System note on new ticket
            Escalated::Reply.create!(
              ticket: new_ticket,
              body: "This ticket was split from #{ticket.reference}.",
              is_internal: true,
              is_system: true,
              is_pinned: false
            )
          end

          Services::NotificationService.dispatch(:ticket_created, ticket: new_ticket)

          new_ticket
        end

        def close(ticket, actor:)
          transition_status(ticket, :closed, actor: actor)
        end

        def reopen(ticket, actor:)
          transition_status(ticket, :reopened, actor: actor)
        end

        def resolve(ticket, actor:)
          transition_status(ticket, :resolved, actor: actor)
        end

        private

        # Each on its own, so one that fails after the commit does not keep the
        # others from going out.
        def announce(&)
          NotificationService.after_commit(&)
        end

        def driver
          Escalated.driver
        end

        def dispatch_tag_events(event, ticket, tags, actor)
          tags.each do |tag|
            Services::NotificationService.dispatch(event, ticket: ticket, tag_id: tag.id, tag_name: tag.name,
                                                          actor: actor)
          end
        end

        def local_driver
          current = driver
          current.is_a?(Escalated::Drivers::LocalDriver) ? current : Escalated::Drivers::LocalDriver.new
        end

        # A plugin hook that raises is logged; it does not stop the ticket.
        def fire_hook(hook, *)
          Escalated.hooks.do_action(hook, *)
        rescue StandardError => e
          Rails.logger.error("[Escalated::TicketService] #{hook} hook failed: #{e.message}")
        end

        # Resolve/create a Contact when inline guest_email is provided
        # and no contact_id is set. Mutates a local copy of the hash
        # so callers passing symbol keys or string keys both work.
        def resolve_contact_params(params)
          params = params.dup
          # Already linked to a Contact — nothing to do.
          return params if params[:contact_id].present? || params['contact_id'].present?

          guest_email = params[:guest_email] || params['guest_email']
          return params if guest_email.blank?

          guest_name = params[:guest_name] || params['guest_name']
          contact = Escalated::Contact.find_or_create_by_email(guest_email, guest_name)
          params[:contact_id] = contact.id
          params
        end
      end
    end
  end
end
