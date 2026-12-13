# frozen_string_literal: true

module Escalated
  module Mcp
    # A JSON-RPC 2.0 error answered in place of a result: an unknown method or
    # tool, or params the method cannot use. Tool failures are not this: they
    # are results with isError, so the model can read them and try again.
    class JsonRpcError < StandardError
      PARSE_ERROR = -32_700
      INVALID_REQUEST = -32_600
      METHOD_NOT_FOUND = -32_601
      INVALID_PARAMS = -32_602
      INTERNAL_ERROR = -32_603

      attr_reader :code, :data

      def initialize(code, message, data = nil)
        @code = code
        @data = data
        super(message)
      end

      def to_error
        error = { code: code, message: message }
        error[:data] = data unless data.nil?
        error
      end
    end

    # A tool call that could not be carried out (a ticket the agent cannot
    # see, a setting that is off). Answered as a tool result with isError and
    # this message, which the model reads.
    class ToolError < StandardError; end
  end
end
