# frozen_string_literal: true

module Escalated
  module Api
    module V1
      class TicketsController < BaseController
        include Escalated::ApiTicketFields

        before_action :set_ticket,
                      only: %i[show reply status priority assign follow apply_macro custom_action tags destroy]
        before_action :check_ticket_policy

        # GET /api/v1/tickets
        def index
          if params.key?(:per_page) && !(1..100).cover?(Integer(params[:per_page].to_s, 10, exception: false))
            return invalid_field(:per_page, 'Expected an integer between 1 and 100.')
          end

          scope = filtered_tickets
          scope = scope.where.not(status: %i[resolved closed]) if %w[1 true].include?(params[:open])
          if params.key?(:updated_since)
            begin
              since = Time.iso8601(params[:updated_since].to_s)
            rescue ArgumentError
              return invalid_field(:updated_since, 'Expected an ISO 8601 timestamp.')
            end
            scope = scope.where(updated_at: since..)
          end

          result = paginate(scope)

          render json: {
            data: result[:data].includes(:requester, :assignee, :department, :tags).map { |t| ticket_list_json(t) },
            meta: result[:meta]
          }
        end

        # GET /api/v1/tickets/:reference
        def show
          render json: {
            data: ticket_detail_json(@ticket)
          }
        end

        # POST /api/v1/tickets
        def create
          params.require(:subject)
          params.require(:description)

          ticket_params = {
            subject: params[:subject],
            description: params[:description],
            requester: current_user,
            priority: params[:priority] || Escalated.configuration.default_priority.to_s,
            department_id: params[:department_id]
          }

          ticket = Services::TicketService.create(ticket_params)

          if params[:tags].present?
            tag_ids = Array(params[:tags]).map(&:to_i)
            Services::TicketService.add_tags(ticket, tag_ids, actor: current_user)
          end

          ticket.reload

          render json: {
            data: ticket_detail_json(ticket),
            message: 'Ticket created.'
          }, status: :created
        end

        # POST /api/v1/tickets/:reference/reply
        def reply
          params.require(:body)

          is_internal = internal_note?

          reply = Services::TicketService.reply(@ticket, {
                                                  body: params[:body],
                                                  author: current_user,
                                                  is_internal: is_internal
                                                })

          render json: {
            data: {
              id: reply.id,
              body: reply.body,
              is_internal_note: reply.is_internal,
              author: {
                id: current_user.id,
                name: current_user.respond_to?(:name) ? current_user.name : current_user.email
              },
              created_at: reply.created_at&.iso8601
            },
            message: is_internal ? 'Note added.' : 'Reply sent.'
          }, status: :created
        end

        # PATCH /api/v1/tickets/:reference/status
        def status
          unless Escalated::Ticket.statuses.key?(params[:status])
            return invalid_field(:status, 'Select a valid status.')
          end

          Services::TicketService.transition_status(
            @ticket,
            params[:status],
            actor: current_user,
            note: params[:note]
          )

          render json: { message: 'Status updated.', status: params[:status] }
        end

        # PATCH /api/v1/tickets/:reference/priority
        def priority
          priority = Escalated::Ticket.type_for_attribute(:priority).cast(params.require(:priority))
          return invalid_field(:priority, 'Select a valid priority.') unless Escalated::Ticket.priorities.key?(priority)

          Services::TicketService.change_priority(@ticket, priority, actor: current_user)

          render json: { message: 'Priority updated.', priority: priority }
        end

        # POST /api/v1/tickets/:reference/assign
        def assign
          agent = Escalated.configuration.user_model.find_by(id: params[:agent_id])
          unless agent && api_owner_agent?(agent) && (!agent.respond_to?(:active?) || agent.active?)
            return invalid_field(:agent_id, 'Select an active agent.')
          end

          Services::AssignmentService.assign(@ticket, agent, actor: current_user)

          render json: { message: 'Ticket assigned.' }
        end

        # POST /api/v1/tickets/:reference/follow
        def follow
          user_id = current_user.id

          if @ticket.followed_by?(user_id)
            @ticket.unfollow(user_id)
            render json: { message: 'Unfollowed ticket.', following: false }
          else
            @ticket.follow(user_id)
            render json: { message: 'Following ticket.', following: true }
          end
        end

        # POST /api/v1/tickets/:reference/apply_macro
        def apply_macro
          # The staff API contract answers a missing or non-integer macro_id
          # with 422, not the 400 that params.require would raise.
          macro_id = params[:macro_id]
          unless macro_id.is_a?(Integer) || macro_id.to_s.match?(/\A\d+\z/)
            return invalid_field(:macro_id, 'The macro id must be an integer.')
          end

          macro = Escalated::Macro.for_agent(current_user.id).find(macro_id.to_i)
          Services::MacroService.apply(macro, @ticket, actor: current_user)

          render json: { message: "Macro \"#{macro.name}\" applied." }
        end

        # POST /api/v1/tickets/:reference/actions/:action_key
        def custom_action
          registry = Escalated.ticket_action_registry
          action = registry.find(params[:action_key])

          if action.nil? || !registry.visible?(action, @ticket, current_user)
            return render json: { error: 'Custom action not found.' }, status: :not_found
          end
          unless registry.enabled?(action, @ticket, current_user)
            return render json: { error: 'Custom action is not enabled.' }, status: :forbidden
          end

          payload = params[:payload].respond_to?(:to_unsafe_h) ? params[:payload].to_unsafe_h : (params[:payload] || {})

          Services::NotificationService.dispatch(
            :custom_action_triggered,
            ticket: @ticket,
            action_key: action[:key].to_s,
            user: current_user,
            payload: payload,
            metadata: registry.metadata(action, @ticket, current_user)
          )

          render json: { message: 'Custom action dispatched.', action: action[:key].to_s }
        end

        # POST /api/v1/tickets/:reference/tags
        def tags
          params.require(:tag_ids)

          new_tag_ids = Array(params[:tag_ids]).map(&:to_i)
          current_tag_ids = @ticket.tags.pluck(:id)

          to_add = new_tag_ids - current_tag_ids
          to_remove = current_tag_ids - new_tag_ids

          Services::TicketService.add_tags(@ticket, to_add, actor: current_user) if to_add.any?
          Services::TicketService.remove_tags(@ticket, to_remove, actor: current_user) if to_remove.any?

          render json: { message: 'Tags updated.' }
        end

        # DELETE /api/v1/tickets/:reference (admin token owned by an admin)
        def destroy
          @ticket.destroy!

          render json: { message: 'Ticket deleted.' }
        end

        private

        def filtered_tickets
          scope = TicketAccess.filter_accounts(Escalated::Ticket.all.recent, params)
          scope = scope.by_ticket_type(params[:ticket_type]) if params[:ticket_type].present?
          scope = scope.where(status: params[:status]) if params[:status].present?
          scope = scope.where(priority: params[:priority]) if params[:priority].present?
          scope = scope.assigned_to(params[:assigned_to]) if params[:assigned_to].present?
          scope = scope.where(department_id: params[:department_id]) if params[:department_id].present?
          scope = scope.unassigned if %w[1 true].include?(params[:unassigned])
          scope = scope.breached_sla if params[:sla_breached] == 'true'
          scope = scope.search(params[:search]) if params[:search].present?

          if params[:tag_ids].present?
            tag_ids = Array(params[:tag_ids]).map(&:to_i)
            scope = scope.joins(:tags).where(Escalated.table_name('tags') => { id: tag_ids }).distinct
          end

          if params[:following] == 'true'
            followers_table = Escalated.table_name('ticket_followers')
            tickets_table = Escalated.table_name('tickets')
            join_sql = "INNER JOIN #{followers_table} " \
                       "ON #{followers_table}.ticket_id = #{tickets_table}.id"
            followed_ticket_ids = Escalated::Ticket
                                  .joins(join_sql)
                                  .where("#{followers_table}.user_id = ?", current_user.id)
                                  .pluck(:id)
            scope = scope.where(id: followed_ticket_ids)
          end
          scope
        end

        def internal_note?
          [true, 'true'].include?(params[:is_internal_note])
        end

        def check_ticket_policy
          policy = Escalated::TicketPolicy.new(current_user, @ticket)
          return if ticket_actions.all? { |ability| policy.public_send(ability) }

          render json: { error: 'Forbidden' }, status: :forbidden
        end

        def ticket_actions
          case action_name
          when 'index' then [:index?]
          when 'create' then [:create?]
          when 'show', 'follow' then [:show?]
          when 'reply' then [:show?, internal_note? ? :note? : :reply?]
          when 'status' then status_actions
          when 'assign' then %i[show? assign?]
          when 'priority' then %i[show? update? priority?]
          when 'tags' then %i[show? tags?]
          when 'destroy' then %i[show? destroy?]
          else %i[show? update?]
          end
        end

        def status_actions
          actions = %i[show? update? status?]
          status = params[:status].to_s
          actions << :close? if Escalated::Support::RoutePermissions::CLOSING_STATUSES.include?(status)
          actions << :reopen? if status == 'reopened'
          actions
        end

        # Deleting a ticket is an admin action (escalated-laravel's staff API
        # puts DELETE /tickets/{ref} behind the admin ability).
        def required_api_ability
          action_name == 'destroy' ? 'admin' : 'agent'
        end

        def set_ticket
          @ticket = Escalated::Ticket.find_by!(reference: params[:reference])
        rescue ActiveRecord::RecordNotFound
          @ticket = Escalated::Ticket.find(params[:reference])
        end

        # Serialize the visible custom actions for a ticket, adding url + method.
        def custom_actions_for(ticket)
          api_prefix = Escalated.configuration.api_prefix.to_s.sub(%r{\A/}, '')
          Escalated.ticket_action_registry.for_ticket(ticket, current_user).map do |action|
            action.merge(
              url: "/#{api_prefix}/tickets/#{ticket.reference}/actions/#{action[:key]}",
              method: 'post'
            )
          end
        end

        def ticket_detail_json(ticket)
          ticket.reload

          replies = ticket.replies.chronological.includes(:author, :attachments)
          activities = ticket.activities.reverse_chronological.limit(20)

          base = ticket_list_json(ticket).merge(
            description: ticket.description,
            **staff_details(ticket),
            metadata: ticket.metadata,
            sla_policy: if ticket.sla_policy
                          {
                            id: ticket.sla_policy.id,
                            name: ticket.sla_policy.name
                          }
                        end,
            sla_first_response_due_at: ticket.sla_first_response_due_at&.iso8601,
            sla_resolution_due_at: ticket.sla_resolution_due_at&.iso8601,
            first_response_at: ticket.first_response_at&.iso8601,
            resolved_at: ticket.resolved_at&.iso8601,
            closed_at: ticket.closed_at&.iso8601,
            reply_count: ticket.replies.count,
            attachment_count: ticket.attachments.count,
            satisfaction_rating: if ticket.satisfaction_rating
                                   {
                                     id: ticket.satisfaction_rating.id,
                                     rating: ticket.satisfaction_rating.rating,
                                     comment: ticket.satisfaction_rating.comment,
                                     created_at: ticket.satisfaction_rating.created_at&.iso8601
                                   }
                                 end,
            pinned_notes: ticket.pinned_notes.includes(:author).map { |n| reply_json(n) },
            replies: replies.map { |r| reply_json(r) },
            activities: activities.map { |a| activity_json(a) },
            requester_ticket_count: ticket.requester ? Escalated::Ticket.where(requester: ticket.requester).count : 0,
            related_tickets: related_tickets_json(ticket),
            custom_actions: custom_actions_for(ticket),
            subjects: Escalated::TicketSerializer.subjects_for(ticket)
          )

          if ticket.chat?
            session = ticket.active_chat_session || ticket.chat_sessions.order(created_at: :desc).first
            base.merge!(
              chat_session_id: session&.id,
              chat_started_at: session&.started_at&.iso8601,
              chat_messages: ticket.replies.chronological.includes(:author).map { |r| chat_message_json(r) },
              chat_metadata: session&.metadata
            )
          end

          base
        end

        def reply_json(reply)
          {
            id: reply.id,
            body: reply.body,
            is_internal: reply.is_internal,
            is_internal_note: reply.is_internal,
            is_system: reply.is_system,
            is_pinned: reply.respond_to?(:is_pinned) ? reply.is_pinned : false,
            author: if reply.author
                      {
                        id: reply.author.id,
                        name: reply.author.respond_to?(:name) ? reply.author.name : reply.author.email,
                        is_agent: reply.author.respond_to?(:escalated_agent?) ? reply.author.escalated_agent? : false
                      }
                    else
                      { name: 'System', is_agent: true }
                    end,
            attachments: reply.attachments.map do |a|
              { id: a.id, filename: a.filename, size: a.human_size, content_type: a.content_type,
                url: Services::AttachmentService.url_for(a) }
            end,
            created_at: reply.created_at&.iso8601
          }
        end

        def activity_json(activity)
          {
            id: activity.id,
            action: activity.action,
            description: activity.description,
            causer: if activity.causer
                      {
                        name: activity.causer.respond_to?(:name) ? activity.causer.name : activity.causer.email
                      }
                    end,
            details: activity.details,
            created_at: activity.created_at&.iso8601,
            created_at_human: "#{ActionController::Base.helpers.time_ago_in_words(activity.created_at)} ago"
          }
        end

        def chat_message_json(reply)
          {
            id: reply.id,
            body: reply.body,
            is_internal_note: reply.is_internal,
            is_agent: reply.author.respond_to?(:escalated_agent?) ? reply.author.escalated_agent? : false,
            author: if reply.author
                      { id: reply.author.id,
                        name: reply.author.respond_to?(:name) ? reply.author.name : reply.author.email }
                    else
                      { name: 'System' }
                    end,
            created_at: reply.created_at&.iso8601
          }
        end

        def related_tickets_json(ticket)
          links = ticket.links_as_parent.includes(:child_ticket) +
                  ticket.links_as_child.includes(:parent_ticket)
          links.map do |link|
            related = link.parent_ticket_id == ticket.id ? link.child_ticket : link.parent_ticket
            { reference: related.reference, subject: related.subject, status: related.status }
          end
        end
      end
    end
  end
end
