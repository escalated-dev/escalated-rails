# frozen_string_literal: true

module Escalated
  # Takes the `code` or `recovery_code` of a request: at the two-factor
  # challenge, and when a user confirms a setup or turns two-factor off. All
  # count towards one limit per user.
  module ChecksTwoFactorCode
    extend ActiveSupport::Concern

    VERIFY_LIMIT = 5
    VERIFY_WINDOW = 60
    # Counts in this process as well, for while the cache store cannot (a null
    # store, or a cache server that is down).
    LOCAL_STORE = ActiveSupport::Cache::MemoryStore.new(size: 1.megabyte)

    # Keep the codes out of the request log, whatever the host filters.
    def process_action(*)
      filters = Array(request.get_header('action_dispatch.parameter_filter'))
      request.set_header('action_dispatch.parameter_filter', filters + [/\A(recovery_)?code\z/])
      super
    end

    private

    # From the request body only: a URL ends up in logs.
    def submitted_two_factor_code(field)
      request.request_parameters[field].to_s
    end

    def using_recovery_code?
      submitted_two_factor_code(:recovery_code).strip.present?
    end

    # Uses the code up: true when it is valid for the enrolment.
    def consume_two_factor_code(two_factor)
      service = Escalated::Services::TwoFactorService.new
      if using_recovery_code?
        recovery = submitted_two_factor_code(:recovery_code)
        recovery.length <= 64 && service.use_recovery_code(two_factor, recovery)
      else
        code = submitted_two_factor_code(:code)
        code.length <= 16 && service.verify_and_consume(two_factor, code)
      end
    end

    def refuse_two_factor_code(action, back_to)
      Rails.logger.info("[Escalated] Two-factor #{action} failed for user #{escalated_current_user.id}")
      field = using_recovery_code? ? :recovery_code : :code
      message = using_recovery_code? ? 'That recovery code is not valid.' : 'That code is not valid.'

      if request.format.json? && request.headers['X-Inertia'].blank?
        render json: { message: message, errors: { field => message } }, status: :unprocessable_content
      else
        redirect_to back_to, status: :see_other, inertia: { errors: { field => message } }
      end
    end

    def throttle_verify!
      store = (Escalated.configuration.two_factor || {}).to_h.symbolize_keys[:cache_store] || Rails.cache
      bucket = Time.current.to_i / VERIFY_WINDOW
      key = "escalated:two_factor_verify:#{escalated_current_user&.id || request.remote_ip}:#{bucket}"
      hits = [LOCAL_STORE, store].filter_map { |counter| two_factor_attempts(counter, key) }.max
      return if hits <= VERIFY_LIMIT

      response.headers['Retry-After'] = VERIFY_WINDOW.to_s
      render plain: 'Too many attempts. Please try again later.', status: :too_many_requests
    end

    # The attempts so far including this one, or nil when the store cannot count.
    def two_factor_attempts(store, key)
      store.increment(key, 1, expires_in: (VERIFY_WINDOW + 5).seconds)
    rescue StandardError, NotImplementedError => e
      Rails.logger.warn("Escalated: the two-factor cache store cannot count attempts: #{e.class}")
      nil
    end
  end
end
