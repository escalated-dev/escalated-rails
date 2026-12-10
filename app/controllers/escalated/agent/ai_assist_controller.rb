# frozen_string_literal: true

module Escalated
  module Agent
    # AI assist for agents (docs/ai-assist.md). Each endpoint answers 404 while
    # AI assist or its feature is off, 429 over the per-agent rate limit and
    # 422 with a readable message when the provider fails. Nothing is sent or
    # saved on the ticket: the answer goes back to the agent's browser only.
    class AiAssistController < Escalated::ApplicationController
      before_action :require_agent!

      def suggest_reply
        answer('suggest_reply', ticket: true) do |ticket|
          { draft: Escalated::Ai::Assist.suggest_reply(ticket, escalated_current_user) }
        end
      end

      def summarize
        answer('summarize', ticket: true) do |ticket|
          { summary: Escalated::Ai::Assist.summarize(ticket, escalated_current_user) }
        end
      end

      def rewrite
        return json_not_found unless Escalated::Ai::Settings.feature_enabled?('rewrite')

        # `params[:action]` is the controller action; the body's own `action`
        # field is read from the request body.
        body = request.request_parameters
        text = body['text']
        action = body['action']
        language = body['language']
        errors = rewrite_errors(text, action, language)
        if errors.any?
          return render json: { message: errors.values.first, errors: errors },
                        status: :unprocessable_content
        end

        answer('rewrite') do
          { text: Escalated::Ai::Assist.rewrite(text.to_s, action.to_s, language.presence, escalated_current_user) }
        end
      end

      private

      def answer(feature, ticket: false)
        return json_not_found unless Escalated::Ai::Settings.feature_enabled?(feature)

        record = ticket ? find_ticket : nil
        # The ticket lookup already applies visibility; this keeps the check
        # here too, so the endpoint never relies on that alone.
        if ticket
          return json_not_found unless record && Escalated::TicketAccess.allowed?(escalated_current_user, record)
          unless Escalated::TicketPolicy.new(escalated_current_user, record).show?
            return render json: { message: 'This action is unauthorized.' }, status: :forbidden
          end
        end

        unless Escalated::Ai::Assist.attempt(escalated_current_user)
          response.headers['Retry-After'] = Escalated::Ai::Assist.retry_after(escalated_current_user).to_s
          return render json: { message: 'Too many AI requests. Try again in a minute.' }, status: :too_many_requests
        end

        render json: yield(record)
      rescue Escalated::Ai::ProviderError => e
        render json: { message: e.message }, status: :unprocessable_content
      end

      def find_ticket
        reference = params[:id].to_s
        Escalated::Ticket.find_by(reference: reference) ||
          (reference.match?(/\A\d+\z/) ? Escalated::Ticket.find_by(id: reference) : nil)
      end

      # A ticket that does not exist, or that this agent cannot see, answers
      # the same 404 as AI assist being off.
      def json_not_found
        render json: { message: 'Not found.' }, status: :not_found
      end

      def rewrite_errors(text, action, language)
        errors = {}
        if !text.is_a?(String) || text.empty?
          errors['text'] = 'The text field is required.'
        elsif text.length > Escalated::Ai::Assist::MAX_REWRITE_CHARACTERS
          errors['text'] =
            "The text may not be longer than #{Escalated::Ai::Assist::MAX_REWRITE_CHARACTERS} characters."
        end
        unless Escalated::Ai::Assist::REWRITE_ACTIONS.include?(action)
          errors['action'] = 'The selected action is invalid.'
        end
        if action == 'translate' && language.to_s.strip.empty?
          errors['language'] = 'The language field is required when action is translate.'
        elsif !language.nil? && (!language.is_a?(String) || language.length > 60)
          errors['language'] = 'The language may not be longer than 60 characters.'
        end
        errors
      end
    end
  end
end
