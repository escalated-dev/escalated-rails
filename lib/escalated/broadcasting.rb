# frozen_string_literal: true

module Escalated
  module Broadcasting
    TICKET_FIELDS = %w[id reference subject status priority].freeze
    CHAT_FIELDS = %w[ticket_id ticket_reference session_id session_status].freeze

    # What each event on a ticket or chat channel gives a requester.
    REQUESTER_FIELDS = {
      'ticket_updated' => TICKET_FIELDS,
      'ticket_status_changed' => TICKET_FIELDS + %w[old_status new_status],
      'ticket_assigned' => TICKET_FIELDS,
      'ticket_escalated' => TICKET_FIELDS,
      'reply_created' => %w[ticket_id ticket_reference reply_id is_internal author],
      'chat_started' => CHAT_FIELDS,
      'chat_assigned' => CHAT_FIELDS,
      'chat_message' => CHAT_FIELDS + %w[reply_id body is_internal author],
      'chat_typing' => CHAT_FIELDS + %w[is_agent],
      'chat_ended' => CHAT_FIELDS,
      'chat_transferred' => CHAT_FIELDS
    }.freeze

    class << self
      def enabled?
        Escalated::EscalatedSetting.get_bool('broadcasting_enabled', default: false)
      end

      def broadcast(channel, event, data)
        return unless enabled?

        payload = {
          event: event.to_s,
          data: data,
          timestamp: Time.current.iso8601
        }

        ActionCable.server.broadcast(channel, payload)
      rescue StandardError => e
        Rails.logger.warn("[Escalated::Broadcasting] Failed to broadcast #{event} to #{channel}: #{e.message}")
      end

      def ticket_channel(ticket)
        "escalated_ticket_#{ticket.respond_to?(:id) ? ticket.id : ticket}"
      end

      def agent_channel(agent_id = nil)
        agent_id ? "escalated_agent_#{agent_id}" : 'escalated_agents'
      end

      # What a requester or chat visitor may see of a message on a ticket or
      # chat channel, or nil when it is not for them. They get public replies
      # and the ticket's own state: no internal notes, no staff ids and no
      # staff email addresses. An event Escalated does not send is the host's
      # own and passes unchanged.
      def for_requester(message, user = nil)
        return message unless message.is_a?(Hash)

        message = message.deep_stringify_keys
        fields = REQUESTER_FIELDS[message['event']]
        return message unless fields

        data = message['data'].to_h
        return nil if data['is_internal']

        data = data.slice(*fields)
        data['author'] = requester_author(data['author'], user) if data['author']
        message.merge('data' => data)
      end

      # Broadcast events

      def ticket_created(ticket)
        broadcast(agent_channel, :ticket_created, ticket_payload(ticket))
      end

      def ticket_updated(ticket)
        broadcast(ticket_channel(ticket), :ticket_updated, ticket_payload(ticket))
        broadcast(agent_channel, :ticket_updated, ticket_payload(ticket))
      end

      def ticket_status_changed(ticket, old_status, new_status)
        data = ticket_payload(ticket).merge(
          old_status: old_status.to_s,
          new_status: new_status.to_s
        )
        broadcast(ticket_channel(ticket), :ticket_status_changed, data)
        broadcast(agent_channel, :ticket_status_changed, data)
      end

      def reply_created(ticket, reply)
        data = {
          ticket_id: ticket.id,
          ticket_reference: ticket.reference,
          reply_id: reply.id,
          is_internal: reply.is_internal,
          author: if reply.author
                    { id: reply.author.id,
                      name: reply.author.respond_to?(:name) ? reply.author.name : reply.author.email }
                  end
        }
        broadcast(ticket_channel(ticket), :reply_created, data)
      end

      def ticket_assigned(ticket, agent)
        data = ticket_payload(ticket).merge(
          assigned_to: if agent
                         { id: agent.id, name: agent.respond_to?(:name) ? agent.name : agent.email }
                       end
        )
        broadcast(ticket_channel(ticket), :ticket_assigned, data)
        broadcast(agent_channel(agent&.id), :ticket_assigned, data) if agent
      end

      def ticket_escalated(ticket)
        broadcast(ticket_channel(ticket), :ticket_escalated, ticket_payload(ticket))
        broadcast(agent_channel, :ticket_escalated, ticket_payload(ticket))
      end

      # Chat events

      def chat_channel(ticket)
        "escalated_chat_#{ticket.respond_to?(:id) ? ticket.id : ticket}"
      end

      def chat_started(ticket, session)
        data = chat_payload(ticket, session)
        broadcast(agent_channel, :chat_started, data)
        broadcast(chat_channel(ticket), :chat_started, data)
      end

      def chat_assigned(ticket, session, agent_id)
        data = chat_payload(ticket, session).merge(agent_id: agent_id)
        broadcast(chat_channel(ticket), :chat_assigned, data)
        broadcast(agent_channel(agent_id), :chat_assigned, data)
        broadcast(agent_channel, :chat_assigned, data)
      end

      def chat_message(ticket, session, reply)
        data = chat_payload(ticket, session).merge(
          reply_id: reply.id,
          body: reply.body,
          is_internal: reply.is_internal,
          author: if reply.author
                    { id: reply.author.id,
                      name: reply.author.respond_to?(:name) ? reply.author.name : reply.author.email }
                  end
        )
        broadcast(chat_channel(ticket), :chat_message, data)
      end

      def chat_typing(ticket, session, is_agent:)
        data = chat_payload(ticket, session).merge(is_agent: is_agent)
        broadcast(chat_channel(ticket), :chat_typing, data)
      end

      def chat_ended(ticket, session)
        data = chat_payload(ticket, session)
        broadcast(chat_channel(ticket), :chat_ended, data)
        broadcast(agent_channel, :chat_ended, data)
      end

      def chat_transferred(ticket, session, old_agent_id, new_agent_id)
        data = chat_payload(ticket, session).merge(
          old_agent_id: old_agent_id,
          new_agent_id: new_agent_id
        )
        broadcast(chat_channel(ticket), :chat_transferred, data)
        broadcast(agent_channel(old_agent_id), :chat_transferred, data) if old_agent_id
        broadcast(agent_channel(new_agent_id), :chat_transferred, data) if new_agent_id
        broadcast(agent_channel, :chat_transferred, data)
      end

      private

      # Staff are named without their id; an email address standing in for a
      # name is left out.
      def requester_author(author, user)
        return author if user && author['id'].to_s == user.id.to_s

        { 'id' => nil, 'name' => (author['name'] unless author['name'].to_s.include?('@')) }
      end

      def ticket_payload(ticket)
        {
          id: ticket.id,
          reference: ticket.reference,
          subject: ticket.subject,
          status: ticket.status,
          priority: ticket.priority
        }
      end

      def chat_payload(ticket, session)
        {
          ticket_id: ticket.id,
          ticket_reference: ticket.reference,
          session_id: session.id,
          session_status: session.status,
          customer_session_id: session.customer_session_id
        }
      end
    end
  end
end
