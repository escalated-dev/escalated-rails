# frozen_string_literal: true

module Escalated
  module ApiTicketFields
    private

    def ticket_list_json(ticket)
      {
        id: ticket.id,
        reference: ticket.reference,
        **TicketAccess.serialize_account(ticket),
        ticket_type: ticket.ticket_type.presence || 'question',
        subject: ticket.subject,
        status: ticket.status,
        status_label: ticket.status.humanize,
        priority: ticket.priority,
        priority_label: ticket.priority.humanize,
        last_customer_reply_at: ticket.last_customer_activity_at&.iso8601,
        requester_name: ticket.requester_name,
        requester_email: ticket.requester_email,
        requester: {
          name: ticket.requester_name,
          email: ticket.requester_email
        },
        assignee: if ticket.assignee
                    {
                      id: ticket.assignee.id,
                      email: ticket.assignee.try(:email),
                      name: ticket.assignee.respond_to?(:name) ? ticket.assignee.name : ticket.assignee.email
                    }
                  end,
        department: if ticket.department
                      {
                        id: ticket.department.id,
                        name: ticket.department.name
                      }
                    end,
        tags: ticket.tags.map { |t| { id: t.id, name: t.name, color: t.color } },
        sla_breached: ticket.sla_breached,
        last_reply_at: ticket.last_reply_at&.iso8601,
        last_reply_author: ticket.last_reply_author,
        is_live_chat: ticket.is_live_chat,
        is_snoozed: ticket.is_snoozed,
        created_at: ticket.created_at&.iso8601,
        updated_at: ticket.updated_at&.iso8601
      }
    end

    def staff_details(ticket)
      {
        channel: ticket.channel,
        external_reference: ticket[:external_reference],
        is_following: ticket.followed_by?(current_user.id),
        followers_count: ticket.followers.count,
        requester: { kind: ticket.guest? ? 'guest' : 'user', id: ticket.requester_id,
                     name: ticket.requester_name, email: ticket.requester_email },
        sla: {
          first_response_due_at: ticket.sla_first_response_due_at&.iso8601,
          first_response_at: ticket.first_response_at&.iso8601,
          first_response_breached: ticket.sla_first_response_breached?,
          resolution_due_at: ticket.sla_resolution_due_at&.iso8601,
          resolution_breached: ticket.sla_resolution_breached?
        }
      }
    end
  end
end
