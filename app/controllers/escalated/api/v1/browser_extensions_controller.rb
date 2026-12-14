# frozen_string_literal: true

module Escalated
  module Api
    module V1
      # Discovery and exchange have no bearer credential yet.
      class BrowserExtensionsController < BaseController
        prepend_before_action :private_response
        skip_before_action :authenticate_api_token!, :enforce_rate_limit!, only: %i[meta exchange]
        before_action :ip_quota, only: %i[meta exchange]

        def meta
          prefix = [request.script_name, Escalated::Support::EmbedConfig.route_prefix].compact_blank.join('/')
          web = "#{request.base_url}/#{prefix.delete_prefix('/')}".delete_suffix('/')
          features = %w[tickets.create tickets.macro tickets.updated_since tickets.open_filter
                        tickets.last_customer_reply_at canned_responses macros auth.revoke]
          features << 'auth.exchange' if Escalated.configuration.ui_enabled?
          data = { api_version: '1.0', backend: 'rails', features: features,
                   connect_url: features.include?('auth.exchange') ? "#{web}/agent/connect-extension" : nil,
                   web_url_template: "#{web}/agent/tickets/{reference}" }
          if extract_bearer_token.present?
            token = ApiToken.active.find_by(token: Digest::SHA256.hexdigest(extract_bearer_token))
          end
          if token && !token.mcp? && token.tokenable && staff?(token.tokenable)
            data[:backend_version] = Gem.loaded_specs.fetch('escalated').version.to_s
          end
          render json: data
        end

        def exchange
          fields = %i[code code_verifier redirect_uri]
          invalid = fields.reject { |key| params[key].is_a?(String) }
          if invalid.any?
            errors = invalid.index_with { ['A string is required.'] }
            return render json: { message: 'Invalid request.', errors: errors }, status: :unprocessable_content
          end

          result = ExtensionCode.exchange(*params.values_at(*fields)) { |user| staff?(user) }
          return render json: result if result

          render json: { message: 'Invalid or expired code.' }, status: :bad_request
        end

        def revoke
          current_api_token.destroy!
          head :no_content
        end

        private

        def staff?(user)
          (!user.respond_to?(:active?) || user.active?) && api_owner_agent?(user)
        end

        def required_api_ability
          nil
        end

        def private_response
          response.headers['Cache-Control'] = 'no-store'
          response.headers['Vary'] = 'Authorization' if action_name == 'meta'
        end

        def ip_quota
          limit = action_name == 'exchange' ? 10 : Escalated.configuration.api_rate_limit
          key = "escalated:extension:#{action_name}:#{request.remote_ip}"
          count = Rails.cache.increment(key, 1, expires_in: 60.seconds)
          set_rate_limit_headers(limit, count ? limit - count : 0)
          return if count && count <= limit

          response.headers['Retry-After'] = '60'
          render json: { message: 'Too many requests.', retry_after: 60 }, status: :too_many_requests
        end
      end
    end
  end
end
