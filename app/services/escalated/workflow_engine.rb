# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'json'

module Escalated
  class WorkflowEngine
    OPERATORS = %w[equals not_equals contains not_contains starts_with ends_with
                   greater_than less_than greater_or_equal less_or_equal is_empty is_not_empty].freeze

    # What the admin form offers: the actions this executor carries out as the
    # builder sends them, { type, value }. `delay` and `send_notification` still
    # execute for workflows already stored with them but are not offered -- the
    # builder's delay carries no remaining_actions to defer (and nothing calls
    # process_delayed_actions), and send_notification only writes a log line.
    ACTION_TYPES = %w[change_status assign_agent change_priority add_tag remove_tag
                      set_department add_note insert_canned_reply send_webhook set_type
                      add_follower].freeze

    def process_event(event_name, ticket, context = {})
      workflows = Escalated::Workflow.for_event(event_name)
      workflows.each do |workflow|
        process_workflow(workflow, ticket, event_name, context)
      end
    end

    def dry_run(workflow, ticket)
      matched = evaluate_conditions(workflow.conditions, ticket)
      moved = ticket.dup
      actions_preview = workflow.actions.map.with_index(1) do |action, done|
        { type: action['type'], value: interpolate_variables(action['value'].to_s, ticket),
          would_execute: matched && applicable?(action, moved, workflow.actions.drop(done)) }
      end
      { matched: matched, actions: actions_preview }
    end

    def process_delayed_actions
      Escalated::DelayedAction.pending.find_each do |delayed|
        ticket = delayed.ticket
        earlier, later = delayed_around(delayed)
        result = execute_single_action(delayed.action_data, ticket, delayed.workflow, later)
        take_back_assignment(ticket, earlier, later) if failed_move?(delayed.action_data, result)
        delayed.update!(executed: true)
      rescue StandardError => e
        Rails.logger.error("Escalated delayed action failed: #{e.message}")
      end
    end

    def evaluate_conditions(conditions, ticket)
      if conditions.is_a?(Hash)
        if conditions.key?('all')
          conditions['all'].all? { |c| evaluate_single_condition(c, ticket) }
        elsif conditions.key?('any')
          # An empty list matches every ticket, under either key.
          conditions['any'].empty? || conditions['any'].any? { |c| evaluate_single_condition(c, ticket) }
        else
          evaluate_single_condition(conditions, ticket)
        end
      elsif conditions.is_a?(Array)
        conditions.all? { |c| evaluate_single_condition(c, ticket) }
      else
        false
      end
    end

    private

    def process_workflow(workflow, ticket, event_name, context)
      at_event = context[:ticket_at_event] || ticket
      matched = evaluate_conditions(workflow.conditions, at_event)
      unless matched
        log_execution(workflow, ticket, event_name, 'skipped', [])
        return
      end

      before = ticket.attributes
      executed_actions = execute_actions(workflow, ticket, context)
      # The next workflow sees what this one changed.
      at_event.assign_attributes(ticket.attributes.reject { |name, value| before[name] == value })
      log_execution(workflow, ticket, event_name, 'success', executed_actions)
    rescue StandardError => e
      log_execution(workflow, ticket, event_name, 'failure', [], e.message)
      Rails.logger.error("Escalated workflow #{workflow.id} failed: #{e.message}")
    end

    def evaluate_single_condition(condition, ticket)
      field = condition['field'].to_s
      operator = condition['operator'] || 'equals'
      expected = condition['value']
      if field == 'account'
        actual = ticket.account_type ? { 'type' => ticket.account_type, 'id' => ticket.account_id } : nil
        return actual.nil? if operator == 'is_empty'
        return !actual.nil? if operator == 'is_not_empty'

        expected = TicketAccess.normalize_identity(expected)
        return false unless expected

        return { 'equals' => actual == expected, 'not_equals' => actual != expected }.fetch(operator, false)
      end
      actual = resolve_field(field, ticket)

      apply_operator(operator, actual, expected)
    end

    def resolve_field(field, ticket)
      case field
      when 'status' then ticket.status
      when 'priority' then ticket.priority
      when 'assigned_to' then ticket.assigned_to
      when 'department_id' then ticket.department_id
      when 'channel' then ticket.channel
      when 'ticket_type' then ticket.ticket_type
      when 'account_type' then ticket.account_type
      when 'account_id' then ticket.account_id
      when 'subject' then ticket.subject
      when 'description' then ticket.description
      when 'tags' then ticket.tags.pluck(:name).join(',')
      when 'hours_since_created' then ((Time.current - ticket.created_at) / 3600.0).round(1)
      when 'hours_since_updated' then ((Time.current - ticket.updated_at) / 3600.0).round(1)
      when 'sla_breached' then ticket.sla_breached
      end
    end

    def apply_operator(operator, actual, expected)
      actual_s = actual.to_s
      expected_s = expected.to_s

      case operator
      when 'equals' then actual_s == expected_s
      when 'not_equals' then actual_s != expected_s
      when 'contains' then actual_s.include?(expected_s)
      when 'not_contains' then actual_s.exclude?(expected_s)
      when 'starts_with' then actual_s.start_with?(expected_s)
      when 'ends_with' then actual_s.end_with?(expected_s)
      when 'greater_than' then actual.to_f > expected.to_f
      when 'less_than' then actual.to_f < expected.to_f
      when 'greater_or_equal' then actual.to_f >= expected.to_f
      when 'less_or_equal' then actual.to_f <= expected.to_f
      when 'is_empty' then actual_s.blank?
      when 'is_not_empty' then actual_s.present?
      else false
      end
    end

    # For the preview: false for a move or an assignment that would be refused.
    # `moved` is a copy of the ticket that follows the moves and is never saved.
    def applicable?(action, moved, later)
      case action['type']
      when 'set_department'
        department = department_for(action['value'])
        moved.department_id = department.id if department
        department.present?
      when 'assign_agent'
        action['value'].blank? || TicketAccess.eligible_agent?(action['value'], moved, next_department_id(later))
      else
        true
      end
    end

    def execute_actions(workflow, ticket, _context)
      executed = []
      workflow.actions.each_with_index do |action, index|
        later = workflow.actions.drop(index + 1)
        result = execute_single_action(action, ticket, workflow, later)
        executed << { type: action['type'], result: result }
        next unless failed_move?(action, result)

        taken_back = take_back_assignment(ticket, workflow.actions.take(index), later)
        executed[taken_back][:result] = 'failed' if taken_back
      end
      executed
    end

    def failed_move?(action, result)
      action['type'] == 'set_department' && result == 'failed'
    end

    # The last assignment may have been checked against the department of a move
    # that then failed. Unassigns the ticket if that user may not have it where
    # it is, or where the next move takes it, and returns the action's index.
    def take_back_assignment(ticket, earlier, later)
      index = earlier.rindex { |action| action['type'] == 'assign_agent' }
      user_id = earlier[index]['value'] if index
      return if user_id.blank? || !TicketAccess.take_back_stored!(ticket, user_id, next_department_id(later))

      Rails.logger.warn("Escalated action assign_agent failed: user #{user_id} cannot be assigned this ticket " \
                        'without the move after it.')
      index
    end

    # Where the next of these actions that can move the ticket moves it to. An
    # assignee has to see the ticket there, unless the next assignment or
    # unassignment comes first.
    def next_department_id(actions)
      actions.take_while { |action| action['type'] != 'assign_agent' }.each do |action|
        department = department_for(action['value']) if action['type'] == 'set_department'
        return department.id if department
      end
      nil
    end

    # What the same `delay` ran before this action, and still has to run after it.
    def delayed_around(delayed)
      # Actions queued by earlier releases have slightly different times.
      moment = (delayed.execute_at - 1.second)..(delayed.execute_at + 1.second)
      batch = Escalated::DelayedAction.where(delayed.slice(:workflow_id, :ticket_id))
                                      .where(execute_at: moment).order(:id)
      [batch.where(executed: true, id: ...delayed.id), batch.where(executed: false, id: (delayed.id + 1)..)]
        .map { |actions| actions.pluck(:action_data) }
    end

    def department_for(value)
      Escalated::Department.find_by(id: value.to_s.to_i)
    end

    def execute_single_action(action, ticket, workflow, later = [])
      action_type = action['type'].to_s
      value = action['value']
      unsaved = ticket.attributes.slice(*ticket.changed)

      case action_type
      when 'change_status'
        ticket.update!(status: value)
      when 'assign_agent'
        TicketAccess.assign_stored!(ticket, value, next_department_id(later))
      when 'change_priority'
        ticket.update!(priority: value)
      when 'add_tag'
        tag = Escalated::Tag.find_or_create_by!(name: value)
        ticket.tags << tag unless ticket.tags.include?(tag)
      when 'remove_tag'
        tag = Escalated::Tag.find_by(name: value)
        ticket.tags.delete(tag) if tag
      when 'set_department'
        department = department_for(value) || raise(ArgumentError, "no department #{value}")
        ticket.update!(department_id: department.id)
      when 'add_note'
        ticket.replies.create!(body: interpolate_variables(value.to_s, ticket), is_internal: true)
      when 'insert_canned_reply'
        ticket.replies.create!(body: interpolate_variables(value.to_s, ticket), is_internal: false,
                               system_authored: true)
      when 'send_webhook'
        send_webhook(action, ticket)
      when 'set_type'
        ticket.update!(ticket_type: value)
      when 'delay'
        # One moment for all of them: it tells which actions belong together.
        execute_at = value.to_i.minutes.from_now
        remaining = action['remaining_actions'] || []
        remaining.each do |remaining_action|
          Escalated::DelayedAction.create!(
            workflow: workflow, ticket: ticket,
            action_data: remaining_action,
            execute_at: execute_at
          )
        end
        return 'delayed'
      when 'add_follower'
        # Passed through as-is: `to_i` turned a UUID or string user key into 0.
        ticket.follow(value)
      when 'send_notification'
        # Placeholder for notification integration
        Rails.logger.info("Escalated workflow notification: #{interpolate_variables(value.to_s, ticket)}")
      end
      'executed'
    rescue StandardError => e
      undo_unsaved_changes(ticket, unsaved)
      Rails.logger.warn("Escalated action #{action_type} failed: #{e.message}")
      'failed'
    end

    # A value an action could not save would fail every later action too. What
    # was unsaved before the action stays.
    def undo_unsaved_changes(ticket, unsaved)
      return unless ticket.changed?

      ticket.restore_attributes
      ticket.assign_attributes(unsaved)
    end

    def send_webhook(action, ticket)
      url = action['url'] || action['value']
      body = {
        event: 'workflow_action',
        ticket: { id: ticket.id, reference: ticket.reference, subject: ticket.subject, status: ticket.status },
        payload: action['payload'] ? interpolate_variables(action['payload'].to_s, ticket) : nil
      }

      # Raises for an address inside the server's own network, so the action is
      # logged as failed. Connect to the address that was checked.
      address = Escalated::Support::OutboundUrl.public_address!(url)
      uri = URI.parse(url)
      http = Net::HTTP.new(uri.hostname, uri.port)
      http.ipaddr = address if address
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = 10
      http.read_timeout = 10

      # request_uri rather than path, which drops the query string.
      request = Net::HTTP::Post.new(uri.request_uri, 'Content-Type' => 'application/json')
      request.body = body.to_json
      http.request(request)
    end

    def interpolate_variables(text, ticket)
      text.gsub(/\{\{(\w+)\}\}/) do |_match|
        var = ::Regexp.last_match(1)
        case var
        when 'ticket_id' then ticket.id
        when 'ticket_ref', 'reference' then ticket.reference
        when 'subject' then ticket.subject
        when 'status' then ticket.status
        when 'priority' then ticket.priority
        when 'assignee' then ticket.assignee.respond_to?(:name) ? ticket.assignee.name : 'Unassigned'
        when 'department' then ticket.department&.name || 'None'
        when 'requester' then ticket.requester_name
        else "{{#{var}}}"
        end
      end
    end

    def log_execution(workflow, ticket, event_name, status, actions, error = nil)
      Escalated::WorkflowLog.create!(
        workflow: workflow, ticket: ticket,
        trigger_event: event_name, status: status,
        actions_executed: actions, error_message: error
      )
    end
  end
end
