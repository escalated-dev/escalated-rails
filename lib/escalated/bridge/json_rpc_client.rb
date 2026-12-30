# frozen_string_literal: true

require 'json'
require 'io/wait'

module Escalated
  module Bridge
    # Low-level JSON-RPC 2.0 client over stdio.
    #
    # Writes newline-delimited JSON to the process stdin and reads responses
    # line-by-line from stdout. The communication is bidirectional — the plugin
    # runtime can send ctx.* callback requests back to the host while we are
    # waiting for a response to our own request.
    class JsonRpcClient
      # Maximum message size: 10 MB
      MAX_MESSAGE_SIZE = 10 * 1024 * 1024
      READ_SIZE = 64 * 1024
      # Seconds for a message that belongs to no call with a deadline of its own.
      WRITE_TIMEOUT = 5

      # @param stdin  [IO]  writable pipe to the subprocess stdin
      # @param stdout [IO]  readable pipe from the subprocess stdout
      def initialize(stdin, stdout)
        @stdin  = stdin
        @stdout = stdout
        # Read, but not yet a whole line.
        @buffer = +''.b
        @next_id = 1
        # The ctx handler of each call being waited for, and answers to them
        # read by a call nested inside.
        @waiting = {}
        @answers = {}
      end

      # Send a JSON-RPC request and block until the matching response arrives.
      # While waiting, any incoming ctx.* requests from the runtime are handled
      # by the provided ctx_handler callable.
      #
      # @param method          [String]
      # @param params          [Hash]
      # @param timeout_seconds [Integer]
      # @param ctx_handler     [#call]   called as ctx_handler.call(method, params) → result
      # @return [Object] The JSON-RPC result
      # @raise [RuntimeError] On timeout or protocol error
      def call(method, params, timeout_seconds, ctx_handler)
        deadline = monotonic_now + timeout_seconds
        id = @next_id
        @next_id += 1

        message = JSON.generate(
          'jsonrpc' => '2.0',
          'method' => method,
          'params' => params,
          'id' => id
        )

        @waiting[id] = ctx_handler
        write_line(message, deadline)
        wait_for_response(id, deadline, ctx_handler)
      ensure
        @waiting.delete(id)
        @answers.delete(id)
      end

      # Send a JSON-RPC notification (no response expected).
      #
      # @param method [String]
      # @param params [Hash]
      def notify(method, params)
        message = JSON.generate(
          'jsonrpc' => '2.0',
          'method' => method,
          'params' => params
        )
        write_line(message)
      end

      # Send a JSON-RPC response back to the runtime (for ctx.* callbacks).
      #
      # @param id     [Integer]
      # @param result [Object]
      def respond(id, result)
        message = JSON.generate(
          'jsonrpc' => '2.0',
          'result' => result,
          'id' => id
        )
        write_line(message)
      end

      # Send a JSON-RPC error response back to the runtime.
      #
      # @param id      [Integer]
      # @param code    [Integer]
      # @param message [String]
      def respond_error(id, code, message)
        payload = JSON.generate(
          'jsonrpc' => '2.0',
          'error' => { 'code' => code, 'message' => message },
          'id' => id
        )
        write_line(payload)
      end

      # Read one line from stdout (blocks until a whole line is there or timeout).
      # What came of an unfinished line is kept for the next read.
      # Returns nil on EOF/error and '' when nothing came in time.
      #
      # @param timeout_seconds [Integer]
      # @return [String, nil]
      def read_line(timeout_seconds)
        deadline = monotonic_now + timeout_seconds

        until (ending = @buffer.index("\n")) || @buffer.bytesize > MAX_MESSAGE_SIZE
          remaining = deadline - monotonic_now
          return '' unless remaining.positive? && @stdout.wait_readable(remaining)

          # Never waits: it returns what is there.
          @buffer << @stdout.readpartial(READ_SIZE)
        end

        # Without an ending, all of it.
        line = @buffer.slice!(0..ending)
        raise 'JSON-RPC message exceeds maximum size of 10 MB' if line.bytesize > MAX_MESSAGE_SIZE

        line.force_encoding(Encoding::UTF_8).chomp
      rescue EOFError
        nil
      end

      private

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # Block until we receive the response for expected_id, dispatching any
      # interleaved ctx.* requests to ctx_handler in the meantime.
      #
      # @param expected_id     [Integer]
      # @param deadline        [Float]   on the monotonic clock
      # @param ctx_handler     [#call]
      # @return [Object]
      def wait_for_response(expected_id, deadline, ctx_handler)
        loop do
          return answer_result(@answers[expected_id]) if @answers.key?(expected_id)

          remaining = deadline - monotonic_now

          raise "JSON-RPC timeout waiting for response to request ##{expected_id}" if remaining <= 0

          line = read_line(remaining)

          raise "JSON-RPC connection lost waiting for response to request ##{expected_id}" if line.nil?

          next if line.empty?

          decoded = begin
            JSON.parse(line)
          rescue JSON::ParserError
            nil
          end

          unless decoded.is_a?(Hash) && decoded.key?('jsonrpc')
            Rails.logger.warn("[Escalated::Bridge] Received invalid JSON-RPC message: #{line[0, 200]}")
            next
          end

          # This is a request FROM the runtime (ctx.* callback)
          if decoded.key?('method')
            handle_incoming_request(decoded, ctx_handler)
            next
          end

          # This is a response to one of our requests
          next unless decoded.key?('id')

          msg_id = decoded['id'].to_i

          if @waiting.key?(msg_id)
            @answers[msg_id] = decoded
            next
          end

          # The late answer to a call that timed out.
          Rails.logger.warn(
            "[Escalated::Bridge] Unexpected response id (expected #{expected_id}, got #{msg_id})"
          )
        end
      end

      def answer_result(answer)
        return answer['result'] unless answer.key?('error')

        raise "JSON-RPC error from plugin runtime: #{answer['error']['message'] || 'unknown error'}"
      end

      # Handle an incoming JSON-RPC request from the plugin runtime.
      # Calls ctx_handler and sends back the response (or error).
      #
      # @param message     [Hash]
      # @param ctx_handler [#call]
      def handle_incoming_request(message, ctx_handler)
        id     = message.key?('id') ? message['id'].to_i : nil
        method = message['method'] || ''
        params = message['params'] || {}

        begin
          # Served in the context of the call it belongs to, which may be one
          # that the present call is nested in; one that timed out has none.
          call_id = params['host_call_id']
          ctx_handler = @waiting[call_id.to_i] if call_id
          raise 'The host call has ended.' if ctx_handler.nil?

          result = ctx_handler.call(method, params)
          respond(id, result) unless id.nil?
        rescue StandardError => e
          Rails.logger.warn("[Escalated::Bridge] ctx handler threw for #{method}: #{e.message}")
          respond_error(id, -32_000, e.message) unless id.nil?
        end
      end

      # Write a newline-terminated line to the subprocess stdin. When the
      # runtime does not take it in time, half a line may be left there, so
      # stdin is closed and the runtime has to be started again.
      #
      # @param data     [String]
      # @param deadline [Float]  on the monotonic clock
      def write_line(data, deadline = monotonic_now + WRITE_TIMEOUT)
        raise 'Plugin runtime stdin is not available' unless @stdin && !@stdin.closed?

        rest = "#{data}\n".b
        until rest.empty?
          written = @stdin.write_nonblock(rest, exception: false)
          if written != :wait_writable
            rest = rest.byteslice(written..)
          elsif (remaining = deadline - monotonic_now).positive?
            @stdin.wait_writable(remaining)
          else
            @stdin.close
            raise 'JSON-RPC timeout writing to the plugin runtime'
          end
        end
      end
    end
  end
end
