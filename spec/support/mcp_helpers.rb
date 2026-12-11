# frozen_string_literal: true

require 'json'

# Helpers for the MCP specs (docs/mcp.md), tagged :mcp. MCP is turned on
# through config.mcp for every example; examples about the off state turn it
# off again.
module McpHelpers
  MCP_URL = '/support/api/v1/mcp'

  # A token of the kind the connect page makes, for this user.
  def mcp_token(user)
    Escalated::ApiToken.create_token(user, 'MCP: Test', ['agent'], nil, kind: 'mcp')[:plain_text_token]
  end

  # POST one JSON-RPC request to the MCP endpoint.
  def mcp_rpc(token, method, params = {}, headers: {}, id: 1)
    message = { jsonrpc: '2.0', method: method }
    message[:id] = id unless id.nil?
    message[:params] = params unless params.empty?
    mcp_raw(token, JSON.generate(message), headers: headers)
  end

  # POST a raw body.
  def mcp_raw(token, body, headers: {})
    all = { 'CONTENT_TYPE' => 'application/json', 'ACCEPT' => 'application/json, text/event-stream' }
    all['Authorization'] = "Bearer #{token}" if token
    post MCP_URL, params: body, headers: all.merge(headers)
  end

  # Call a tool; returns the JSON-RPC result.
  def mcp_tool(token, name, arguments = {})
    mcp_rpc(token, 'tools/call', { name: name, arguments: arguments })
    expect(response).to have_http_status(:ok)
    json = response.parsed_body
    expect(json).not_to have_key('error')
    json['result']
  end

  def mcp_json
    JSON.parse(response.body)
  end

  def mcp_config(values)
    Escalated.configuration.mcp = Escalated.configuration.mcp.merge(values)
  end
end

RSpec.configure do |config|
  config.include McpHelpers, :mcp
  # The staff API rate limit counts in Rails.cache.
  config.before(:each, :mcp) do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
  end
  config.around(:each, :mcp) do |example|
    previous = Escalated.configuration.mcp
    Escalated.configuration.mcp = { enabled: true }
    example.run
  ensure
    Escalated.configuration.mcp = previous
  end
end
