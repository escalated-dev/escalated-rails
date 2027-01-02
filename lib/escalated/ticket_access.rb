# frozen_string_literal: true

require 'active_support/current_attributes'
require 'active_support/concern'

module Escalated
  module TicketAccess
    class InvalidAccountFilter < ArgumentError; end

    # The user a ticket was to be assigned to is not staff or cannot see it.
    class InvalidAssignee < ArgumentError; end

    class Context < ActiveSupport::CurrentAttributes
      attribute :actor
    end

    module Controller
      extend ActiveSupport::Concern

      included do
        prepend_around_action :with_ticket_access
        rescue_from TicketAccess::InvalidAccountFilter, with: :invalid_account_filter
        rescue_from TicketAccess::InvalidAssignee, with: :invalid_assignee
      end

      private

      # A JSON client gets a 422; a controller serving pages overrides this to
      # send a page visit back with the errors (Escalated::ApplicationController).
      def invalid_account_filter(error)
        render json: { errors: { account: [error.message] } }, status: :unprocessable_content
      end

      def invalid_assignee(error)
        render json: { message: error.message, errors: { agent_id: [error.message] } }, status: :unprocessable_content
      end

      def with_ticket_access(&)
        TicketAccess.with_actor(-> { respond_to?(:current_user, true) ? current_user : nil }, &)
      end
    end

    module_function

    def with_actor(actor, &)
      Context.set(actor: actor, &)
    end

    def current_actor
      Context.actor.respond_to?(:call) ? Context.actor.call : Context.actor
    end

    def accounts
      { enabled: false, scope_agents: false, resolver: nil }.merge(Escalated.configuration.accounts || {})
    end

    def validate!
      config = Escalated.configuration
      unless %w[all department].include?(config.visibility.to_s)
        raise ArgumentError, 'Ticket visibility must be all or department'
      end

      if accounts[:scope_agents] && (!accounts[:enabled] || !accounts[:resolver].respond_to?(:call))
        raise ArgumentError, 'Account visibility requires accounts.enabled and a resolver'
      end
      if config.mode.to_s == 'cloud' && (config.visibility.to_s != 'all' || accounts[:enabled] || config.sla[:targeted])
        raise ArgumentError, 'Local ticket access and targeted SLAs are unavailable in cloud-only mode'
      end
    end

    def restricted?(user = current_actor)
      validate!
      return false if user.nil? || (user.respond_to?(:escalated_admin?) && user.escalated_admin?)

      (Escalated.configuration.visibility.to_s == 'department' || accounts[:scope_agents]) &&
        user.respond_to?(:escalated_agent?) && user.escalated_agent?
    end

    def department_ids(user)
      # Query the package pivot without joining the host user table.
      connection = Escalated::Department.connection
      table = connection.quote_table_name(Escalated.table_name('department_agents'))
      connection.select_values("SELECT department_id FROM #{table} WHERE agent_id = #{connection.quote(user.id)}")
    end

    def resolve_account(model)
      return nil unless model && accounts[:enabled] && accounts[:resolver]

      account = accounts[:resolver].call(model)
      unless account.nil? || (account.is_a?(ActiveRecord::Base) && account.persisted?)
        raise ArgumentError, 'Account resolver must return a persisted model or nil'
      end

      account
    end

    def identity(model)
      model && { 'type' => model.class.polymorphic_name, 'id' => model.id.to_s }
    end

    def normalize_identity(value)
      return nil unless value.is_a?(Hash)

      value = value.stringify_keys
      return nil unless value['type'].is_a?(String) && value['type'].present?
      return nil unless (value['id'].is_a?(String) || value['id'].is_a?(Integer)) && value['id'].to_s.present?

      { 'type' => value['type'], 'id' => value['id'].to_s }
    end

    def apply(scope, user = current_actor)
      return scope.all unless restricted?(user)

      if Escalated.configuration.visibility.to_s == 'department'
        scope = scope.where(department_id: department_ids(user))
      end
      if accounts[:scope_agents]
        account = identity(resolve_account(user))
        return scope.none unless account

        scope = where_account(scope, account)
      end
      scope
    end

    def allowed?(user, ticket)
      return true unless restricted?(user)

      if Escalated.configuration.visibility.to_s == 'department'
        departments = department_ids(user).map(&:to_s)
        return false if ticket.department_id.nil? || departments.exclude?(ticket.department_id.to_s)
      end

      if accounts[:scope_agents]
        account = identity(resolve_account(user))
        return false unless account && ticket.account_type == account['type'] && ticket.account_id == account['id']
      end
      true
    end

    def children(scope, *columns)
      return scope.all unless restricted?

      columns = [:ticket_id] if columns.empty?
      columns.reduce(scope) { |query, column| query.where(column => Escalated::Ticket.select(:id)) }
    end

    def filter_accounts(scope, params)
      return scope unless accounts[:enabled] && (params.key?(:account_type) || params.key?(:account_id))

      account = normalize_identity(type: params[:account_type], id: params[:account_id])
      raise InvalidAccountFilter, 'Account filters require account_type and account_id' unless account

      where_account(scope, account)
    end

    def where_account(scope, account)
      scope = scope.where(account_type: account['type'], account_id: account['id'])
      # utf8mb4_bin is case-sensitive but still ignores trailing spaces on MySQL.
      if scope.connection.adapter_name.downcase.include?('mysql')
        table = scope.connection.quote_table_name(scope.table_name)
        scope = scope.where("CAST(#{table}.account_type AS BINARY) = CAST(? AS BINARY) AND " \
                            "CAST(#{table}.account_id AS BINARY) = CAST(? AS BINARY)", account['type'], account['id'])
      end
      scope
    end

    def assignment_candidates(ticket = nil)
      users = Escalated.configuration.user_model
      return [] unless users.respond_to?(:escalated_agents)

      users.escalated_agents.filter_map do |user|
        next if ticket && !allowed?(user, ticket)

        { id: user.id, name: user.respond_to?(:name) ? user.name : user.email, email: user.email }
      end
    end

    def restrictions_enabled?
      Escalated.configuration.visibility.to_s == 'department' || accounts[:scope_agents]
    end

    def chat_allowed?(user, ticket, guest_session = nil)
      return !restrictions_enabled? || Escalated::TicketPolicy.new(user, ticket).show? if user
      # A ticket id can be guessed; the visitor's private session token cannot.
      return false if guest_session.blank?

      with_actor(nil) do
        Escalated::ChatSession.for_visitor_token(guest_session, Escalated::ChatSession.where(ticket_id: ticket.id))
      end.present?
    end

    def eligible_agent?(agent_id, ticket, department_id = nil)
      assignable?(Escalated.configuration.user_model.find_by(id: agent_id), ticket, department_id)
    end

    # Assigns the ticket for a stored action (workflow, automation, escalation
    # rule) and returns the user. A blank id unassigns it. Raises
    # InvalidAssignee when there is no such user or they may not be assigned
    # the ticket as it is now: it may have moved since it was loaded. With a
    # department_id they are checked against the ticket in that department, for
    # a ticket about to move there.
    def assign_stored!(ticket, user_id, department_id = nil)
      # Locking reloads the ticket, and refuses one with unsaved changes.
      ticket.save! if ticket.changed?
      ticket.with_lock do
        user = Escalated.configuration.user_model.find_by(id: user_id) if user_id.present?
        if user_id.present? && !(user && assignable?(user, ticket, department_id))
          raise InvalidAssignee, "User #{user_id} cannot be assigned this ticket."
        end

        ticket.update!(assigned_to: user&.id)
        user
      end
    end

    # Unassigns the ticket if it is still assigned to this user and they may not
    # have it (any more), and tells whether it did. Arguments as assign_stored!.
    def take_back_stored!(ticket, user_id, department_id = nil)
      ticket.save! if ticket.changed?
      ticket.with_lock do
        user = Escalated.configuration.user_model.find_by(id: user_id)
        next false if user.nil? || ticket.assigned_to.to_s != user.id.to_s || assignable?(user, ticket, department_id)

        ticket.update!(assigned_to: nil)
      end
    end

    # Tickets and chats go only to staff who can see the ticket.
    def assignable?(user, ticket, department_id = nil)
      ticket = ticket.dup.tap { |moved| moved.department_id = department_id } if department_id
      staff = %i[escalated_agent? escalated_admin?].any? { |gate| user.respond_to?(gate) && user.public_send(gate) }
      staff && allowed?(user, ticket)
    end

    def serialize_account(ticket)
      accounts[:enabled] ? { account_type: ticket.account_type, account_id: ticket.account_id } : {}
    end
  end
end
