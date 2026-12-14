# frozen_string_literal: true

module Escalated
  module Agent
    class BrowserExtensionsController < Escalated::ApplicationController
      CALLBACK = %r{\Ahttps://([a-p]{32})\.chromiumapp\.org/\z}
      CONSENT = %i[show approve deny].freeze

      prepend_before_action :protect_page
      before_action :require_staff
      before_action :validate_consent, only: CONSENT
      rescue_from ActionController::InvalidAuthenticityToken, with: -> { head :forbidden }

      def index
        render_page 'Escalated/Agent/BrowserExtensions', {
          tokens: owned.order(id: :desc).map do |token|
            token.slice(:id, :name, :extension_id, :created_at, :last_used_at, :expires_at)
          end,
          revoke_url_template: "#{escalated.agent_extensions_path}/__ID__"
        }
      end

      def show
        render_page 'Escalated/Agent/ConnectExtension', {
          client_name: @consent[:client_name], extension_id: @extension_id,
          origin_host: "#{@extension_id}.chromiumapp.org", params: @consent,
          approve_url: escalated.agent_extension_approve_path, deny_url: escalated.agent_extension_deny_path
        }
      end

      def approve
        code = ExtensionCode.issue(escalated_current_user, @consent, @extension_id)
        callback(code: code)
      end

      def deny
        callback(error: 'access_denied')
      end

      def destroy
        token = owned.find_by(id: params[:id])
        return head(:not_found) unless token

        token.destroy!
        redirect_to escalated.agent_extensions_path, status: :see_other
      end

      private

      def owned
        ApiToken.where(tokenable: escalated_current_user, kind: ExtensionCode::KIND)
      end

      def protect_page
        response.headers['Cache-Control'] = 'no-store'
        response.headers['Content-Security-Policy'] = "frame-ancestors 'none'"
        response.headers['X-Frame-Options'] = 'DENY'
        response.headers['Referrer-Policy'] = 'no-referrer'
        return unless CONSENT.include?(action_name.to_sym)

        uri = params[:redirect_uri]
        @extension_id = uri[CALLBACK, 1] if uri.is_a?(String)
        head(:bad_request) unless @extension_id
      end

      def require_staff
        user = escalated_current_user
        unless user
          login = Escalated::RouteList.routes.dig('login', :uri) || 'login'
          return redirect_to "/#{login}?#{URI.encode_www_form(return_to: request.fullpath)}"
        end
        return head(:forbidden) if user.respond_to?(:active?) && !user.active?
        return head(:forbidden) unless current_user_data&.dig(:is_agent) || current_user_data&.dig(:is_admin)

        require_agent!
      end

      def validate_consent
        @state = params[:state] if params[:state].is_a?(String) && params[:state].present?
        challenge = params[:code_challenge]
        unless @state && params[:code_challenge_method] == 'S256' &&
               challenge.is_a?(String) && challenge.match?(/\A[A-Za-z0-9_-]{43}\z/)
          return callback(error: 'invalid_request')
        end

        name = params[:client_name]
        @consent = { client_name: name.is_a?(String) ? name[0, 64] : '', state: @state,
                     redirect_uri: params[:redirect_uri], code_challenge: challenge, code_challenge_method: 'S256' }
      end

      def callback(**values)
        url = "#{params[:redirect_uri]}?#{URI.encode_www_form(values.merge(state: @state).compact)}"
        return redirect_to(url, allow_other_host: true) if request.headers['X-Inertia'].blank?

        response.headers['X-Inertia-Location'] = url
        head :conflict
      end
    end
  end
end
