# frozen_string_literal: true

module Escalated
  module Admin
    class ApiTokensController < Escalated::ApplicationController
      include Escalated::InertiaForms

      before_action :require_admin!
      before_action :set_token, only: %i[update destroy]

      def index
        tokens = Escalated::ApiToken.includes(:tokenable).order(created_at: :desc).map do |token|
          {
            id: token.id,
            name: token.name,
            kind: token.kind,
            extension_id: token.extension_id,
            user_name: token.tokenable.respond_to?(:name) ? token.tokenable.name : token.tokenable&.email,
            user_email: token.tokenable&.email,
            abilities: token.abilities,
            last_used_at: token.last_used_at&.iso8601,
            last_used_ip: token.last_used_ip,
            expires_at: token.expires_at&.iso8601,
            is_expired: token.expired?,
            created_at: token.created_at&.iso8601
          }
        end

        users = agent_list

        render_page 'Escalated/Admin/ApiTokens/Index', {
          tokens: tokens,
          users: users,
          api_enabled: Escalated.configuration.api_enabled
        }
      end

      def create
        user = Escalated.configuration.user_model.find(params[:user_id])
        problem = owner_problem(user)
        return refuse_token(:user_id, problem) if problem

        expires_at = (params[:expires_in_days].to_i.days.from_now if params[:expires_in_days].present?)

        abilities = params[:abilities].present? ? Array(params[:abilities]) : ['*']

        result = Escalated::ApiToken.create_token(
          user,
          params[:name],
          abilities,
          expires_at
        )

        redirect_back_or_to(
          escalated.admin_api_tokens_path, flash: {
            success: 'API token created.',
            plain_text_token: result[:plain_text_token]
          }
        )
      end

      def update
        update_attrs = {}
        update_attrs[:name] = params[:name] if params[:name].present?
        update_attrs[:abilities] = Array(params[:abilities]) if params[:abilities].present?

        # Locked, so the abilities compared are the ones replaced.
        problem = @token.with_lock do
          refusal = owner_problem(@token.tokenable) if adds_abilities?(update_attrs[:abilities])
          @token.update!(update_attrs) unless refusal
          refusal
        end
        return refuse_token(:abilities, problem) if problem

        redirect_back_or_to(
          escalated.admin_api_tokens_path, flash: { success: 'Token updated.' }
        )
      end

      def destroy
        @token.destroy!

        redirect_back_or_to(
          escalated.admin_api_tokens_path, flash: { success: 'Token revoked.' }
        )
      end

      private

      def set_token
        @token = Escalated::ApiToken.find(params[:id])
      end

      # Adding abilities is as good as a new token; a rename or fewer abilities
      # needs no check.
      def adds_abilities?(abilities)
        current = @token.abilities || []
        current.exclude?('*') && (Array(abilities) - current).any?
      end

      # Why the signed-in admin may not hold a token of this owner, or nil. A
      # token acts as its owner, so the owner must be staff and, while roles &
      # permissions is on, hold no permission the admin lacks.
      def owner_problem(owner)
        staff = %i[escalated_agent? escalated_admin?].any? { |gate| owner.respond_to?(gate) && owner.public_send(gate) }
        return 'API tokens can only be given to staff.' unless staff
        return unless Escalated::Support::AccessFeatures.roles_permissions?

        missing = ['api_token.manage', *Escalated::AccessControl.permission_slugs(owner.id)] -
                  Escalated::AccessControl.permission_slugs(escalated_current_user.id)
        'This user has permissions you do not have.' if missing.any?
      end

      def refuse_token(field, message)
        redirect_back_with_form_errors({ field => message }, escalated.admin_api_tokens_path)
      end

      def agent_list
        if Escalated.configuration.user_model.respond_to?(:escalated_agents)
          Escalated.configuration.user_model.escalated_agents.map do |a|
            { id: a.id, name: a.respond_to?(:name) ? a.name : a.email, email: a.email }
          end
        else
          []
        end
      end
    end
  end
end
