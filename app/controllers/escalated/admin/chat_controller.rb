# frozen_string_literal: true

module Escalated
  module Admin
    class ChatController < Escalated::ApplicationController
      before_action :require_agent!
      before_action :set_session, only: %i[accept end_chat transfer message typing]

      # GET /admin/chat
      def index
        sessions = Escalated::ChatSession.active.includes(:ticket, :agent).recent

        render json: {
          sessions: sessions.map { |s| session_json(s) },
          agent_status: current_agent_status
        }
      end

      # GET /admin/chat/queue
      def queue
        sessions = Escalated::ChatSession.waiting.includes(:ticket).recent

        render json: {
          queue: sessions.map { |s| session_json(s) },
          queue_size: sessions.size
        }
      end

      # POST /admin/chat/:id/accept
      def accept
        unless Services::ChatSessionService.assign_agent(@session, escalated_current_user.id, only_waiting: true)
          render json: { error: 'Chat is not in waiting state' }, status: :unprocessable_content
          return
        end

        Services::CapacityService.new.increment_load(escalated_current_user.id, channel: 'chat')

        render json: { session: session_json(@session.reload) }
      rescue ArgumentError => e
        render json: { error: e.message }, status: :unprocessable_content
      end

      # POST /admin/chat/:id/end
      def end_chat
        Services::ChatSessionService.end_chat(@session, ended_by: escalated_current_user)
        render json: { session: session_json(@session.reload) }
      end

      # POST /admin/chat/:id/transfer
      def transfer
        # The body is {"agent_id", "department_id"} (either or both), as
        # escalated-laravel reads it; the older {"type", "id"} is read too.
        # `id` comes from the body, not the path.
        body = request.request_parameters
        agent_id = body['agent_id'].presence
        department_id = body['department_id'].presence
        case body['type']
        when 'agent' then agent_id ||= body['id'].presence
        when 'department' then department_id ||= body['id'].presence
        end

        unless agent_id || department_id
          render json: { error: 'Provide an agent_id or department_id.' }, status: :unprocessable_content
          return
        end
        if department_id && !Escalated::Department.exists?(id: department_id)
          render json: { error: 'The selected department_id is invalid.' }, status: :unprocessable_content
          return
        end

        Services::ChatSessionService.transfer_chat(@session, agent_id, department_id: department_id)
        render json: { session: session_json(@session.reload) }
      rescue ArgumentError => e
        render json: { error: e.message }, status: :unprocessable_content
      end

      # POST /admin/chat/update_status
      def update_status
        profile = Escalated::AgentProfile.find_or_create_by(user_id: escalated_current_user.id) do |p|
          p.agent_type = 'full'
        end

        unless Escalated::AgentProfile::CHAT_STATUSES.include?(params[:status])
          render json: { error: 'Invalid status' }, status: :unprocessable_content
          return
        end

        # The same field as the agent route (escalated.agent.status); this
        # route is kept as an alias for it.
        profile.update!(chat_status: params[:status])
        render json: { status: profile.chat_status, agent_status: profile.chat_status }
      end

      # POST /admin/chat/:id/message
      def message
        reply = Services::ChatSessionService.send_message(
          @session,
          body: params[:body],
          author: escalated_current_user,
          is_internal: [true, 'true'].include?(params[:is_internal])
        )

        render json: { reply: reply_json(reply) }
      end

      # POST /admin/chat/:id/typing
      def typing
        Services::ChatSessionService.update_typing(@session, is_agent: true)
        head :no_content
      end

      private

      def set_session
        @session = Escalated::ChatSession.find(params[:id])
      end

      def current_agent_status
        profile = Escalated::AgentProfile.find_by(user_id: escalated_current_user.id)
        profile&.chat_status || 'offline'
      end

      def session_json(session)
        {
          id: session.id,
          ticket_id: session.ticket_id,
          ticket_reference: session.ticket&.reference,
          ticket_subject: session.ticket&.subject,
          customer_session_id: session.customer_session_id,
          agent_id: session.agent_id,
          status: session.status,
          started_at: session.started_at&.iso8601,
          ended_at: session.ended_at&.iso8601,
          duration: session.duration&.to_i,
          rating: session.rating,
          created_at: session.created_at&.iso8601
        }
      end

      def reply_json(reply)
        {
          id: reply.id,
          body: reply.body,
          is_internal: reply.is_internal,
          author: if reply.author
                    {
                      id: reply.author.id,
                      name: reply.author.respond_to?(:name) ? reply.author.name : reply.author.email
                    }
                  end,
          created_at: reply.created_at&.iso8601
        }
      end
    end
  end
end
