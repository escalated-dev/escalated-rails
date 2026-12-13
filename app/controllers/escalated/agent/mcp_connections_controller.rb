# frozen_string_literal: true

module Escalated
  module Agent
    # "Connect an AI assistant": the agent's own MCP tokens (docs/mcp.md).
    #
    # Creating one answers JSON with the plain-text token, once: it is never
    # stored or shown again (only its hash is kept). The tokens are staff API
    # tokens of kind `mcp` with the `agent` ability, named "MCP: <name>", and
    # work only on the MCP endpoint. Every route answers 404 while MCP is off.
    class McpConnectionsController < Escalated::ApplicationController
      NAME_MAX = 64

      before_action :require_agent!
      before_action :require_mcp!

      def index
        render_page 'Escalated/Agent/ConnectAiAssistant', {
          mcp_url: Escalated::Mcp::Settings.endpoint_url(request),
          tokens: own_tokens.order(created_at: :desc, id: :desc).map { |token| present(token) },
          create_url: escalated.agent_mcp_tokens_path,
          revoke_url_template: escalated.agent_mcp_token_path('__ID__'),
          settings: {
            allow_customer_replies: Escalated::Mcp::Settings.allow_customer_replies?,
            allow_ticket_updates: Escalated::Mcp::Settings.allow_ticket_updates?
          }
        }
      end

      def create
        name = params[:name]
        error = name_error(name)
        return render json: { message: error, errors: { name: [error] } }, status: :unprocessable_content if error

        result = Escalated::ApiToken.create_token(
          escalated_current_user,
          "#{Escalated::Mcp::Settings::TOKEN_NAME_PREFIX}#{name.strip}",
          ['agent'],
          nil,
          kind: Escalated::Mcp::Settings::TOKEN_KIND
        )

        response.headers['Cache-Control'] = 'no-store'
        render json: {
          token: present(result[:token]),
          plain_text_token: result[:plain_text_token],
          mcp_url: Escalated::Mcp::Settings.endpoint_url(request)
        }, status: :created
      end

      # Another user's token, or one that is not an MCP token, is a 404.
      def destroy
        token = own_tokens.find_by(id: params[:id].to_s.match?(/\A\d+\z/) ? params[:id].to_i : nil)
        return head(:not_found) unless token

        token.destroy!
        return render json: { message: 'Token revoked.' } if request.format.json? && request.headers['X-Inertia'].blank?

        redirect_back_or_to escalated.agent_mcp_path, status: :see_other
      end

      private

      def require_mcp!
        head(:not_found) unless Escalated::Mcp::Settings.enabled?
      end

      def own_tokens
        user = escalated_current_user
        Escalated::ApiToken.where(tokenable_type: user.class.name, tokenable_id: user.id,
                                  kind: Escalated::Mcp::Settings::TOKEN_KIND)
      end

      def name_error(name)
        return 'The name field is required.' if name.nil? || (name.is_a?(String) && name.strip.empty?)
        return 'The name field must be a string.' unless name.is_a?(String)
        return "The name field must not be greater than #{NAME_MAX} characters." if name.length > NAME_MAX

        nil
      end

      def present(token)
        prefix = Escalated::Mcp::Settings::TOKEN_NAME_PREFIX
        {
          id: token.id,
          name: token.name.start_with?(prefix) ? token.name.delete_prefix(prefix) : token.name,
          created_at: token.created_at&.iso8601,
          last_used_at: token.last_used_at&.iso8601,
          expires_at: token.expires_at&.iso8601
        }
      end
    end
  end
end
