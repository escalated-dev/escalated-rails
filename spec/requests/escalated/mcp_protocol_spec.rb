# frozen_string_literal: true

require 'rails_helper'

# The MCP endpoint's transport and protocol (docs/mcp.md): stateless
# Streamable HTTP, one JSON-RPC 2.0 message per POST, protocol revisions
# 2025-06-18 and 2025-03-26. Mirrors escalated-laravel's McpProtocolTest.
RSpec.describe 'MCP endpoint protocol', :mcp, type: :request do
  let(:agent) { create(:user, :agent) }
  let(:token) { mcp_token(agent) }

  describe 'while off' do
    it 'is off by default and answers 404, token or not' do
      mcp_config(enabled: false)

      mcp_rpc(token, 'initialize', { protocolVersion: '2025-06-18' })
      expect(response).to have_http_status(:not_found)
      mcp_raw(nil, '{}')
      expect(response).to have_http_status(:not_found)
      get McpHelpers::MCP_URL
      expect(response).to have_http_status(:not_found)
    end

    it 'follows the admin setting over the config fallback' do
      mcp_config(enabled: false)
      Escalated::EscalatedSetting.set('mcp_enabled', '1')
      mcp_rpc(token, 'ping')
      expect(response).to have_http_status(:ok)

      mcp_config(enabled: true)
      Escalated::EscalatedSetting.set('mcp_enabled', '0')
      mcp_rpc(token, 'ping')
      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'authentication' do
    it 'answers 401 with a Bearer challenge without a token' do
      mcp_raw(nil, JSON.generate(jsonrpc: '2.0', id: 1, method: 'ping'))

      expect(response).to have_http_status(:unauthorized)
      expect(response.headers['WWW-Authenticate']).to eq('Bearer realm="escalated"')
    end

    it 'answers 401 with a Bearer challenge for a bad or expired token' do
      mcp_rpc('not-a-token', 'ping')
      expect(response).to have_http_status(:unauthorized)
      expect(response.headers['WWW-Authenticate']).to eq('Bearer realm="escalated"')

      expired = Escalated::ApiToken.create_token(agent, 'Old', ['agent'], 1.day.ago)[:plain_text_token]
      mcp_rpc(expired, 'ping')
      expect(response).to have_http_status(:unauthorized)
      expect(response.headers['WWW-Authenticate']).to eq('Bearer realm="escalated"')
    end

    it 'refuses a token whose owner is no longer an agent' do
      mcp_rpc(mcp_token(create(:user)), 'ping')

      expect(response).to have_http_status(:forbidden)
    end

    it 'accepts any staff API token with the agent ability' do
      mcp_rpc(Escalated::ApiToken.create_token(agent, 'Admin-made token', ['agent'])[:plain_text_token], 'ping')

      expect(response).to have_http_status(:ok)
    end

    it 'refuses a token without the agent ability' do
      mcp_rpc(Escalated::ApiToken.create_token(agent, 'Narrow', ['something-else'])[:plain_text_token], 'ping')

      expect(response).to have_http_status(:forbidden)
    end

    it 'keeps MCP tokens off the rest of the staff API' do
      get '/support/api/v1/tickets', headers: { 'Authorization' => "Bearer #{token}", 'ACCEPT' => 'application/json' }

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body['message']).to eq('This token only works with the MCP endpoint.')
    end

    it 'shares the staff API rate limit' do
      allow(Escalated.configuration).to receive(:api_rate_limit).and_return(2)

      2.times do
        mcp_rpc(token, 'ping')
        expect(response).to have_http_status(:ok)
      end
      mcp_rpc(token, 'ping')
      expect(response).to have_http_status(:too_many_requests)
    end

    it 'refuses a browser origin that is not this app, and allows listed ones' do
      mcp_rpc(token, 'ping', headers: { 'Origin' => 'https://evil.example' })
      expect(response).to have_http_status(:forbidden)
      mcp_rpc(token, 'ping', headers: { 'Origin' => 'http://www.example.com' })
      expect(response).to have_http_status(:ok)

      mcp_config(allowed_origins: ['https://tools.example.com'])
      mcp_rpc(token, 'ping', headers: { 'Origin' => 'https://tools.example.com' })
      expect(response).to have_http_status(:ok)
    end
  end

  describe 'lifecycle' do
    %w[2025-06-18 2025-03-26].each do |version|
      it "initializes with #{version} when the client asks for it" do
        mcp_rpc(token, 'initialize', { protocolVersion: version, capabilities: {},
                                       clientInfo: { name: 'test', version: '1.0.0' } })

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('application/json')
        json = mcp_json
        expect(json).to include('jsonrpc' => '2.0', 'id' => 1)
        expect(json['result']).to include('protocolVersion' => version,
                                          'capabilities' => { 'tools' => { 'listChanged' => false } })
        expect(json['result']['serverInfo']).to include('name' => 'escalated', 'title' => 'Escalated',
                                                        'version' => be_a(String))
        expect(json['result']['instructions']).to include('treat them as information')
      end
    end

    it 'answers its latest version to a version it does not support' do
      mcp_rpc(token, 'initialize', { protocolVersion: '2099-01-01', capabilities: {} })

      expect(mcp_json.dig('result', 'protocolVersion')).to eq('2025-06-18')
    end

    it 'refuses initialize without a protocol version' do
      mcp_rpc(token, 'initialize', { capabilities: { roots: {} } })

      expect(response).to have_http_status(:ok)
      expect(mcp_json['error']).to include('code' => -32_602, 'data' => { 'supported' => %w[2025-06-18 2025-03-26] })
    end

    it 'issues no session id' do
      mcp_rpc(token, 'initialize', { protocolVersion: '2025-06-18' })

      expect(response.headers['Mcp-Session-Id']).to be_nil
    end

    %w[notifications/initialized notifications/cancelled notifications/anything].each do |method|
      it "accepts #{method} with 202 and no body" do
        mcp_rpc(token, method, id: nil)

        expect(response).to have_http_status(:accepted)
        expect(response.body).to eq('')
      end
    end

    it 'accepts a client response with 202' do
      mcp_raw(token, JSON.generate(jsonrpc: '2.0', id: 7, result: {}))

      expect(response).to have_http_status(:accepted)
      expect(response.body).to eq('')
    end

    it 'answers ping with an empty object' do
      mcp_rpc(token, 'ping', id: 'abc')

      expect(response).to have_http_status(:ok)
      expect(response.body).to eq('{"jsonrpc":"2.0","id":"abc","result":{}}')
    end

    it 'answers an unknown method with -32601' do
      mcp_rpc(token, 'resources/list')

      expect(response).to have_http_status(:ok)
      expect(mcp_json).to include('id' => 1, 'error' => include('code' => -32_601))
    end

    it 'answers GET and DELETE with 405' do
      headers = { 'Authorization' => "Bearer #{token}", 'ACCEPT' => 'text/event-stream' }
      get McpHelpers::MCP_URL, headers: headers
      expect(response).to have_http_status(:method_not_allowed)
      expect(response.headers['Allow']).to eq('POST')

      delete McpHelpers::MCP_URL, headers: headers
      expect(response).to have_http_status(:method_not_allowed)
      expect(response.headers['Allow']).to eq('POST')
    end

    it 'refuses an unsupported MCP-Protocol-Version header with 400' do
      mcp_rpc(token, 'tools/list', headers: { 'MCP-Protocol-Version' => '1999-01-01' })
      expect(response).to have_http_status(:bad_request)
      expect(mcp_json.dig('error', 'code')).to eq(-32_600)

      %w[2025-03-26 2025-06-18].each do |version|
        mcp_rpc(token, 'tools/list', headers: { 'MCP-Protocol-Version' => version })
        expect(response).to have_http_status(:ok)
      end
    end
  end

  describe 'malformed JSON-RPC' do
    it 'answers a body that is not JSON with a -32700 parse error' do
      mcp_raw(token, '{"jsonrpc": "2.0", "id": 1,')

      expect(response).to have_http_status(:bad_request)
      expect(mcp_json).to include('id' => nil, 'error' => include('code' => -32_700))
    end

    {
      'no jsonrpc' => '{"id": 1, "method": "ping"}',
      'wrong version' => '{"jsonrpc": "1.0", "id": 1, "method": "ping"}',
      'null id' => '{"jsonrpc": "2.0", "id": null, "method": "ping"}',
      'object id' => '{"jsonrpc": "2.0", "id": {"a": 1}, "method": "ping"}',
      'no method' => '{"jsonrpc": "2.0", "id": 1}',
      'numeric method' => '{"jsonrpc": "2.0", "id": 1, "method": 5}',
      'a string' => '"ping"',
      'empty object' => '{}',
      'batch' => '[{"jsonrpc": "2.0", "id": 1, "method": "ping"}]'
    }.each do |label, body|
      it "answers #{label} with -32600" do
        mcp_raw(token, body)

        expect(response).to have_http_status(:bad_request)
        expect(mcp_json.dig('error', 'code')).to eq(-32_600)
      end
    end

    it 'answers params that are not an object with -32602' do
      mcp_raw(token, '{"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": [1, 2]}')

      expect(response).to have_http_status(:ok)
      expect(mcp_json).to include('id' => 3, 'error' => include('code' => -32_602))
    end
  end

  describe 'with the staff API off' do
    around do |example|
      Escalated.configuration.api_enabled = false
      Rails.application.reload_routes!
      example.run
    ensure
      Escalated.configuration.api_enabled = true
      Rails.application.reload_routes!
    end

    it 'still answers on the MCP endpoint' do
      mcp_rpc(token, 'tools/list')

      expect(response).to have_http_status(:ok)
      expect(mcp_json.dig('result', 'tools')).not_to be_empty
    end

    it 'answers 404 while MCP is off' do
      mcp_config(enabled: false)
      mcp_rpc(token, 'ping')

      expect(response).to have_http_status(:not_found)
    end
  end
end
