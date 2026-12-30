# frozen_string_literal: true

module Escalated
  # Who is on the other end of an Escalated channel.
  module StaffChannel
    private

    def staff?
      (current_user.respond_to?(:escalated_agent?) && current_user.escalated_agent?) ||
        (current_user.respond_to?(:escalated_admin?) && current_user.escalated_admin?) || false
    end

    # Action Cable does not run the controllers' two-factor check. A cable
    # server without the application's session cannot tell who passed it, so
    # staff who need two-factor are refused there.
    def two_factor_pending?
      staff? && Escalated::Support::TwoFactorSession.pending?(cable_session, current_user)
    end

    def cable_session
      connection.send(:request).session
    end

    # Staff get the whole message, anyone else what a requester may see.
    def relay(message)
      message = Escalated::Broadcasting.for_requester(message, current_user) unless staff?
      transmit(message) if message
    end
  end
end
