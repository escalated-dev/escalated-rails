# frozen_string_literal: true

module Escalated
  module Api
    module V1
      class BaseController < ActionController::API
        include Escalated::ApiAuthentication
        include Escalated::ApiRateLimiting
        include Escalated::TicketAccess::Controller
        include Escalated::AccessControl

        before_action :check_api_enabled!
        before_action :authenticate_api_token!
        before_action :enforce_rate_limit!
        # API tokens act as their owner: with roles & permissions on, the
        # owner's roles must grant the action's permission too.
        before_action :enforce_route_permissions!, if: -> { current_user.present? }

        rescue_from ActiveRecord::RecordNotFound, with: :not_found
        rescue_from ActiveRecord::RecordInvalid, with: :unprocessable

        private

        def check_api_enabled!
          return if Escalated.configuration.api_enabled

          render json: { message: 'API is not enabled.' }, status: :not_found
        end

        def current_user
          @current_api_user
        end

        def not_found
          render json: { message: 'The requested resource was not found.' }, status: :not_found
        end

        def unprocessable(exception)
          render json: {
            message: 'Validation failed.',
            errors: exception.record.errors.to_hash
          }, status: :unprocessable_content
        end

        def invalid_field(field, message)
          render json: { message: 'Validation failed.', errors: { field => [message] } }, status: :unprocessable_content
        end

        def paginate(scope, per_page: 15)
          page = (params[:page] || 1).to_i
          per = (params[:per_page] || per_page).to_i

          total = scope.count
          records = scope.offset((page - 1) * per).limit(per)

          {
            data: records,
            meta: {
              current_page: page,
              per_page: per,
              total: total,
              last_page: [(total.to_f / per).ceil, 1].max,
              total_pages: (total.to_f / per).ceil
            }
          }
        end
      end
    end
  end
end
