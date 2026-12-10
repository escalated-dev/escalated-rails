# frozen_string_literal: true

module Escalated
  module Ai
    # A provider call failed. The message is safe to show an agent or admin: it
    # is the provider's own error text (trimmed), or a plain description of a
    # timeout or unreadable answer. It never contains the API key.
    class ProviderError < StandardError
      attr_reader :status

      def initialize(message, status: nil)
        @status = status
        super(message)
      end
    end

    TOKEN_LIMIT_MESSAGE = 'The model used up the output token limit before answering. ' \
                          'Raise "Max output tokens" in AI assist settings.'

    # What a provider returned for one completion.
    Result = Struct.new(:text, :input_tokens, :output_tokens, :model, keyword_init: true)
  end
end
