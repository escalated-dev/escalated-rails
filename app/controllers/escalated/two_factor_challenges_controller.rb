# frozen_string_literal: true

module Escalated
  # The second step after the host's password login (ADR
  # 2026-10-29-configurable-access-features): renders the shared
  # Auth/TwoFactorChallenge page and checks a TOTP or recovery code. 404 while
  # two-factor is switched off.
  class TwoFactorChallengesController < Escalated::ApplicationController
    include Escalated::ChecksTwoFactorCode

    self.escalated_two_factor_route = :challenge

    before_action :ensure_two_factor_enabled!
    before_action :require_staff!
    before_action :throttle_verify!, only: :create

    def show
      if enrolment.nil? || Escalated::Support::TwoFactorSession.passed?(session, escalated_current_user)
        return redirect_to(intended_or_home)
      end

      render_page 'Escalated/Auth/TwoFactorChallenge', {
        action: escalated.two_factor_challenge_url,
        error: flash[:error].to_s
      }
    end

    def create
      return redirect_to(intended_or_home, status: :see_other) if enrolment.nil?

      unless consume_two_factor_code(enrolment)
        return refuse_two_factor_code('challenge', escalated.two_factor_challenge_path)
      end

      intended = Escalated::Support::TwoFactorSession.take_intended(session)
      renew_session
      Escalated::Support::TwoFactorSession.mark_passed(session, escalated_current_user)
      redirect_to(intended || home_path, status: :see_other)
    end

    private

    def enrolment
      @enrolment ||= Escalated::Services::TwoFactorService.confirmed_for(escalated_current_user)
    end

    # A new session id, keeping the session's data (the host's login with it).
    def renew_session
      kept = session.to_hash.except('session_id', '_csrf_token')
      reset_session
      kept.each { |key, value| session[key] = value }
    end

    def intended_or_home
      Escalated::Support::TwoFactorSession.take_intended(session) || home_path
    end

    def home_path
      current_user_data&.dig(:is_agent) ? escalated.agent_dashboard_path : escalated.admin_reports_path
    end

    def ensure_two_factor_enabled!
      head :not_found unless Escalated::Support::AccessFeatures.two_factor?
    end
  end
end
