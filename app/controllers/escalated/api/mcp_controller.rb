# frozen_string_literal: true

require 'json'

module Escalated
  module Api
    # The MCP endpoint (docs/mcp.md): Streamable HTTP, stateless, one JSON-RPC
    # 2.0 message per POST and one JSON answer (no SSE stream, no session id).
    # GET and DELETE answer 405, as the transport allows for a server that
    # offers neither a server-to-client stream nor sessions.
    #
    # Drawn whether or not the staff API is on. In order: 404 while an admin
    # has not turned MCP on, 403 for a browser Origin that is not allowed,
    # the staff API token check (with `WWW-Authenticate` on a 401), the staff
    # API rate limit. Each tool checks the permission it needs.
    class McpController < ActionController::API
      include Escalated::ApiAuthentication
      include Escalated::ApiRateLimiting
      include Escalated::TicketAccess::Controller
      include Escalated::AccessControl

      before_action :guard_mcp_endpoint!
      before_action :authenticate_api_token!
      before_action :enforce_rate_limit!
      before_action :enforce_route_permissions!, if: -> { current_user.present? }

      # Rails parses a JSON body into params the first time they are read.
      rescue_from ActionDispatch::Http::Parameters::ParseError do
        rpc_error(nil, Escalated::Mcp::JsonRpcError::PARSE_ERROR, 'Parse error: the body is not valid JSON.',
                  status: :bad_request)
      end

      def handle
        return head(:method_not_allowed, 'Allow' => 'POST') unless request.post?

        message = parse_message
        return if performed?

        answer(message)
      end

      private

      def current_user
        @current_api_user
      end

      def mcp_token_allowed?
        true
      end

      def render_api_auth_error(message, status)
        response.headers['WWW-Authenticate'] = 'Bearer realm="escalated"' if status == :unauthorized
        super
      end

      def guard_mcp_endpoint!
        return head(:not_found) unless Escalated::Mcp::Settings.enabled?

        origin = request.headers['Origin']
        return if origin.nil? || origin_allowed?(origin)

        render json: { message: 'This origin may not use the MCP endpoint.' }, status: :forbidden
      end

      # The transport's DNS rebinding rule: a browser Origin must be this
      # app's own, `config.app_url`'s, or listed in `config.mcp[:allowed_origins]`.
      # Desktop and command-line clients send no Origin.
      def origin_allowed?(origin)
        origin = origin.to_s.downcase.delete_suffix('/')
        candidates = [request.base_url, Escalated.configuration.app_url.to_s, *Escalated::Mcp::Settings.allowed_origins]
        candidates.any? { |candidate| normalised_origin(candidate) == origin }
      end

      # scheme://host[:port], lower case, the port only when the URL gives one.
      def normalised_origin(url)
        match = url.to_s.match(%r{\A([a-z][a-z0-9+.-]*)://([^/?#:]+)(:\d+)?}i)
        match && "#{match[1]}://#{match[2]}#{match[3]}".downcase
      end

      def parse_message
        message = JSON.parse(request.raw_post.to_s, max_nesting: 64)
        unless message.is_a?(Hash) && !message.empty?
          reason = if message.is_a?(Array) && !message.empty?
                     'Batch requests are not supported: send one JSON-RPC message per request.'
                   else
                     'Invalid Request: expected a JSON-RPC 2.0 message object.'
                   end
          return rpc_error(nil, Escalated::Mcp::JsonRpcError::INVALID_REQUEST, reason, status: :bad_request)
        end

        message
      rescue JSON::ParserError
        rpc_error(nil, Escalated::Mcp::JsonRpcError::PARSE_ERROR, 'Parse error: the body is not valid JSON.',
                  status: :bad_request)
      end

      def answer(message)
        has_id = message.key?('id')
        id = message['id']
        valid_id = id.is_a?(String) || id.is_a?(Integer)
        reply_id = valid_id ? id : nil

        if message['jsonrpc'] != '2.0' || (has_id && !valid_id)
          return rpc_error(reply_id, Escalated::Mcp::JsonRpcError::INVALID_REQUEST,
                           'Invalid Request: expected "jsonrpc": "2.0" and a string or number id.',
                           status: :bad_request)
        end

        method = message['method']
        if method.nil?
          # A client's response to a server request. This server sends none,
          # so there is nothing to match it to: accept and drop it.
          return head(:accepted) if has_id && (message.key?('result') || message.key?('error'))

          return rpc_error(reply_id, Escalated::Mcp::JsonRpcError::INVALID_REQUEST, 'Invalid Request: no method.',
                           status: :bad_request)
        end
        unless method.is_a?(String) && !method.empty?
          return rpc_error(reply_id, Escalated::Mcp::JsonRpcError::INVALID_REQUEST,
                           'Invalid Request: method must be a string.', status: :bad_request)
        end

        # A notification (no id): notifications/initialized, cancelled, ...
        return head(:accepted) unless has_id

        call_method(id, method, message)
      end

      def call_method(id, method, message)
        version = request.headers['MCP-Protocol-Version']
        if method != 'initialize' && !version.nil? && !Escalated::Mcp::Server.supports_version?(version)
          return rpc_error(id, Escalated::Mcp::JsonRpcError::INVALID_REQUEST,
                           "Unsupported MCP-Protocol-Version: #{version}.",
                           data: { supported: Escalated::Mcp::Server::PROTOCOL_VERSIONS }, status: :bad_request)
        end

        params = message.fetch('params', {})
        params = {} if params.nil?
        unless params.is_a?(Hash)
          return rpc_error(id, Escalated::Mcp::JsonRpcError::INVALID_PARAMS,
                           'Invalid params: params must be an object.')
        end

        result = Escalated::Mcp::Server.call(method, params, current_user)
        render json: { jsonrpc: '2.0', id: id, result: result }
      rescue Escalated::Mcp::JsonRpcError => e
        render json: { jsonrpc: '2.0', id: id, error: e.to_error }
      rescue StandardError => e
        Rails.logger.error("[Escalated::Mcp] #{e.class}: #{e.message}")
        rpc_error(id, Escalated::Mcp::JsonRpcError::INTERNAL_ERROR, 'Internal error.')
      end

      def rpc_error(id, code, message, data: nil, status: :ok)
        error = Escalated::Mcp::JsonRpcError.new(code, message, data)
        render json: { jsonrpc: '2.0', id: id, error: error.to_error }, status: status
        nil
      end
    end
  end
end
