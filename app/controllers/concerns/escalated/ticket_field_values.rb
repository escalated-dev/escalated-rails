# frozen_string_literal: true

module Escalated
  # Reads the status or priority a ticket page submits, by its name or its number.
  module TicketFieldValues
    extend ActiveSupport::Concern

    private

    # The value's name, or nil after answering with an error on the field.
    def submitted_ticket_value(field, fallback)
      name = Escalated::Ticket.type_for_attribute(field).cast(params[field])
      return name if Escalated::Ticket.defined_enums[field.to_s].key?(name)

      message = "Select a valid #{field}."
      if request.format.json? && request.headers['X-Inertia'].blank?
        render json: { message: message, errors: { field => [message] } }, status: :unprocessable_content
      else
        redirect_back_or_to(fallback, alert: message, inertia: { errors: { field => message } })
      end
      nil
    end
  end
end
