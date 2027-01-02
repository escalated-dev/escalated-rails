# frozen_string_literal: true

module Escalated
  module Agent
    class TicketsController < Escalated::ApplicationController
      include Escalated::Agent::TicketCustomActions
      include Escalated::Agent::TicketWorkspace
      include Escalated::TicketFieldValues

      before_action :require_agent!
      before_action :set_ticket,
                    only: %i[show update reply note assign status priority tags department apply_macro
                             follow presence pin]

      def index
        requested = Support::TicketListFilters.from_query(request.query_parameters)
        errors = Support::TicketListFilters.errors(requested)
        return invalid_list_filters(errors, escalated.agent_tickets_path) if errors.any?

        inbox = Services::AgentInbox.new(escalated_current_user)
        filters = inbox.normalise_filters(requested)
        queue = inbox.queue_for(filters)
        inbox.remember(session, queue)
        filters = inbox.list_filters(filters, queue)

        scope = TicketAccess.filter_accounts(Escalated::Ticket.all, params)
        scope = Support::TicketListFilters.apply(scope, filters, escalated_current_user)
        scope = Support::TicketListFilters.order(scope, filters)

        result = paginate(scope)
        rows = result[:data].includes(:requester, :department, :assignee, :tags).to_a
        panel = Services::TicketReads.row_fields(escalated_current_user, rows)

        render_page 'Escalated/Agent/TicketIndex', {
          # TicketList reads `tickets.data`; a bare array rendered "No tickets found".
          tickets: paginated_page(result, rows.map { |t| ticket_list_json(t).merge(panel[t.id] || {}) }),
          meta: result[:meta],
          filters: {
            status: params[:status],
            priority: params[:priority],
            ticket_type: params[:ticket_type],
            assigned_to: params[:assigned_to],
            department_id: params[:department_id],
            unassigned: params[:unassigned],
            sla_breached: params[:sla_breached],
            search: params[:search],
            following: params[:following],
            **requested.slice('open', 'sla_at_risk', 'resolved_today', 'updated_within_hours', 'assigned', 'view')
          }.compact,
          departments: Escalated::Department.active.ordered.map { |d| { id: d.id, name: d.name } },
          agents: agent_list,
          tags: Escalated::Tag.ordered.map { |t| { id: t.id, name: t.name, color: t.color } },
          statuses: Escalated::Ticket.statuses.keys,
          priorities: Escalated::Ticket.priorities.keys,
          ticket_types: Escalated::Ticket::TICKET_TYPES,
          queue: inbox.queue_prop(queue),
          **inbox.inbox_prop(queue)
        }
      end

      def show
        authorize @ticket, policy_class: Escalated::TicketPolicy

        replies = @ticket.replies.chronological.includes(:author, :attachments)
        activities = @ticket.activities.reverse_chronological.limit(50)
        @ticket.ticket_subjects.load
        inbox = Services::AgentInbox.new(escalated_current_user)
        queue = inbox.recalled(session)
        panel = Services::TicketReads.opened(escalated_current_user, @ticket)

        render_page 'Escalated/Agent/TicketShow', {
          # The page reads the thread and activity from `ticket.replies` and
          # `ticket.activities`, not from props beside the ticket.
          ticket: ticket_detail_json(@ticket).merge(panel).merge(
            replies: replies.map { |r| reply_json(r) },
            activities: activities.map { |a| activity_json(a) }
          ),
          departments: Escalated::Department.active.ordered.map { |d| { id: d.id, name: d.name } },
          agents: agent_list,
          tags: Escalated::Tag.ordered.map { |t| { id: t.id, name: t.name, color: t.color } },
          cannedResponses: Escalated::CannedResponse.for_user(escalated_current_user.id).ordered.map do |c|
            { id: c.id, title: c.title, body: c.body, shortcode: c.shortcode }
          end,
          macros: Escalated::Macro.for_agent(escalated_current_user.id).ordered.map do |m|
            { id: m.id, name: m.name, description: m.description, actions: m.actions }
          end,
          is_following: @ticket.followed_by?(escalated_current_user.id),
          followers_count: @ticket.followers.count,
          customActions: custom_actions_for(@ticket),
          statuses: Escalated::Ticket.statuses.keys,
          priorities: Escalated::Ticket.priorities.keys,
          # AI assist (docs/ai-assist.md): nil while it is off.
          queue: inbox.queue_prop(queue), ai: Escalated::Ai::Settings.page_prop,
          **inbox.inbox_prop(queue)
        }
      end

      def update
        authorize @ticket, policy_class: Escalated::TicketPolicy

        Services::TicketService.update(@ticket, update_params, actor: escalated_current_user)
        redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.updated')
      end

      def reply
        authorize @ticket, policy_class: Escalated::TicketPolicy

        reply = Services::TicketService.reply(@ticket, {
                                                body: params[:body],
                                                author: escalated_current_user,
                                                is_internal: false
                                              })

        Services::AttachmentService.attach(reply, params[:attachments]) if params[:attachments].present?

        redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.reply_sent')
      end

      def note
        authorize @ticket, policy_class: Escalated::TicketPolicy

        Services::TicketService.reply(@ticket, {
                                        body: params[:body],
                                        author: escalated_current_user,
                                        is_internal: true
                                      })

        redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.note_added')
      end

      def assign
        authorize @ticket, policy_class: Escalated::TicketPolicy

        if params[:agent_id].present?
          agent = Escalated.configuration.user_model.find(params[:agent_id])
          Services::AssignmentService.assign(@ticket, agent, actor: escalated_current_user)
          redirect_to agent_ticket_path(@ticket),
                      notice: I18n.t('escalated.ticket.assigned',
                                     name: agent.respond_to?(:name) ? agent.name : agent.email)
        else
          Services::AssignmentService.unassign(@ticket, actor: escalated_current_user)
          redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.unassigned')
        end
      end

      def status
        authorize @ticket, policy_class: Escalated::TicketPolicy

        status = submitted_ticket_value(:status, agent_ticket_path(@ticket))
        return unless status

        Services::TicketService.transition_status(@ticket, status, actor: escalated_current_user, note: params[:note])

        redirect_to agent_ticket_path(@ticket),
                    notice: I18n.t('escalated.ticket.status_updated', status: status.humanize)
      end

      def priority
        authorize @ticket, policy_class: Escalated::TicketPolicy

        priority = submitted_ticket_value(:priority, agent_ticket_path(@ticket))
        return unless priority

        Services::TicketService.change_priority(@ticket, priority, actor: escalated_current_user)
        redirect_to agent_ticket_path(@ticket),
                    notice: I18n.t('escalated.ticket.priority_updated', priority: priority)
      end

      def tags
        authorize @ticket, policy_class: Escalated::TicketPolicy

        if params[:add_tag_ids].present?
          Services::TicketService.add_tags(@ticket, params[:add_tag_ids], actor: escalated_current_user)
        end

        if params[:remove_tag_ids].present?
          Services::TicketService.remove_tags(@ticket, params[:remove_tag_ids], actor: escalated_current_user)
        end

        redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.tags_updated')
      end

      def department
        authorize @ticket, policy_class: Escalated::TicketPolicy

        dept = Escalated::Department.find(params[:department_id])
        Services::TicketService.change_department(@ticket, dept, actor: escalated_current_user)
        redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.department_updated', name: dept.name)
      end

      def apply_macro
        authorize @ticket, policy_class: Escalated::TicketPolicy

        macro = Escalated::Macro.for_agent(escalated_current_user.id).find(params[:macro_id])
        Services::MacroService.apply(macro, @ticket, actor: escalated_current_user)

        redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.macro_applied', name: macro.name)
      end

      def follow
        authorize @ticket, policy_class: Escalated::TicketPolicy

        if @ticket.followed_by?(escalated_current_user.id)
          @ticket.unfollow(escalated_current_user.id)
          redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.unfollowed')
        else
          @ticket.follow(escalated_current_user.id)
          redirect_to agent_ticket_path(@ticket), notice: I18n.t('escalated.ticket.following')
        end
      end

      def presence
        user_id = escalated_current_user.id
        user_name = if escalated_current_user.respond_to?(:name)
                      escalated_current_user.name
                    else
                      escalated_current_user.email
                    end
        cache_key = "escalated.presence.#{@ticket.id}.#{user_id}"

        Rails.cache.write(cache_key, { id: user_id, name: user_name }, expires_in: 30.seconds)

        # Track active user IDs for this ticket
        list_key = "escalated.presence_list.#{@ticket.id}"
        active_ids = Rails.cache.read(list_key) || []
        active_ids << user_id unless active_ids.include?(user_id)
        Rails.cache.write(list_key, active_ids, expires_in: 2.minutes)

        # Collect viewers (exclude current user)
        viewers = []
        active_ids.each do |uid|
          next if uid == user_id

          viewer = Rails.cache.read("escalated.presence.#{@ticket.id}.#{uid}")
          viewers << viewer if viewer
        end

        render json: { viewers: viewers }
      end

      def pin
        reply = @ticket.replies.find(params[:reply_id])

        unless reply.is_internal
          redirect_to agent_ticket_path(@ticket), alert: I18n.t('escalated.ticket.only_internal_notes_pinned')
          return
        end

        reply.update!(is_pinned: !reply.is_pinned)

        redirect_to agent_ticket_path(@ticket),
                    notice: if reply.is_pinned
                              I18n.t('escalated.ticket.note_pinned')
                            else
                              I18n.t('escalated.ticket.note_unpinned')
                            end
      end

      private

      def set_ticket
        @ticket = Escalated::Ticket.find_by!(reference: params[:id])
      rescue ActiveRecord::RecordNotFound
        @ticket = Escalated::Ticket.find(params[:id])
      end

      def update_params
        params.expect(ticket: %i[subject description])
      end

      def agent_ticket_path(ticket)
        escalated.agent_ticket_path(ticket)
      end

      def agent_list
        TicketAccess.assignment_candidates(@ticket)
      end

      def ticket_list_json(ticket)
        {
          id: ticket.id,
          reference: ticket.reference,
          **TicketAccess.serialize_account(ticket),
          subject: ticket.subject,
          status: ticket.status,
          priority: ticket.priority,
          ticket_type: ticket.ticket_type,
          requester_name: ticket.requester_name,
          requester_email: ticket.requester_email,
          requester: {
            name: ticket.requester.respond_to?(:name) ? ticket.requester.name : ticket.requester&.email
          },
          assignee: if ticket.assignee
                      {
                        id: ticket.assignee.id,
                        name: ticket.assignee.respond_to?(:name) ? ticket.assignee.name : ticket.assignee.email
                      }
                    end,
          assigned_to: ticket.assigned_to,
          department: ticket.department ? { id: ticket.department.id, name: ticket.department.name } : nil,
          tags: ticket.tags.map { |t| { id: t.id, name: t.name, color: t.color } },
          sla_breached: ticket.sla_breached,
          last_reply_at: ticket.last_reply_at&.iso8601,
          last_reply_author: ticket.last_reply_author,
          latest_reply: Support::TicketListFilters.latest_reply_json(ticket),
          is_live_chat: ticket.is_live_chat,
          is_snoozed: ticket.is_snoozed,
          created_at: ticket.created_at&.iso8601,
          updated_at: ticket.updated_at&.iso8601
        }
      end

      def ticket_detail_json(ticket)
        base = ticket_list_json(ticket).merge(
          description: ticket.description,
          metadata: ticket.metadata,
          sla_policy: ticket.sla_policy ? { id: ticket.sla_policy.id, name: ticket.sla_policy.name } : nil,
          sla_first_response_due_at: ticket.sla_first_response_due_at&.iso8601,
          sla_resolution_due_at: ticket.sla_resolution_due_at&.iso8601,
          **ticket_sidebar_sla_json(ticket),
          first_response_at: ticket.first_response_at&.iso8601,
          resolved_at: ticket.resolved_at&.iso8601,
          closed_at: ticket.closed_at&.iso8601,
          reply_count: ticket.replies.count,
          attachment_count: ticket.attachments.count,
          attachments: ticket.attachments.map do |a|
            { id: a.id, filename: a.filename, size: a.human_size, content_type: a.content_type,
              url: Services::AttachmentService.url_for(a) }
          end,
          satisfaction_rating: if ticket.satisfaction_rating
                                 {
                                   id: ticket.satisfaction_rating.id,
                                   rating: ticket.satisfaction_rating.rating,
                                   comment: ticket.satisfaction_rating.comment,
                                   created_at: ticket.satisfaction_rating.created_at&.iso8601
                                 }
                               end,
          pinned_notes: ticket.pinned_notes.includes(:author).map { |n| reply_json(n) },
          requester_ticket_count: ticket.requester ? Escalated::Ticket.where(requester: ticket.requester).count : 0,
          requester_tickets: requester_tickets_json(ticket),
          related_tickets: related_tickets_json(ticket),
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
          created_at_human: "#{helpers.time_ago_in_words(activity.created_at)} ago"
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
