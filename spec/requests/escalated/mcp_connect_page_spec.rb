# frozen_string_literal: true

require 'rails_helper'

# The agent's "Connect an AI assistant" page and Admin > Settings > MCP
# (docs/mcp.md). Mirrors escalated-laravel's McpConnectPageTest.
RSpec.describe 'MCP connect page and settings', :mcp, type: :request do
  let(:agent) { create(:user, :agent) }
  let(:admin) { create(:user, :admin) }
  let(:signed_in) { { user: agent } }
  let(:page_url) { '/support/agent/ai-assistants' }
  let(:tokens_url) { '/support/agent/ai-assistants/tokens' }
  let(:json_headers) { { 'ACCEPT' => 'application/json' } }

  before do
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user) { signed_in[:user] }
  end

  def as(user)
    signed_in[:user] = user
  end

  def mcp_kind_token(user, name)
    Escalated::ApiToken.create_token(user, name, ['agent'], nil, kind: 'mcp')[:token]
  end

  def shared(path = '/support/agent/tickets')
    get path
    expect(response).to have_http_status(:ok)
    inertia_page['props']['escalated']
  end

  def mcp_on
    Escalated::EscalatedSetting.set('mcp_enabled', '1')
  end

  describe 'while MCP is off' do
    before { mcp_config(enabled: false) }

    it 'answers 404 on every agent route' do
      token = mcp_kind_token(agent, 'MCP: Old')

      get page_url
      expect(response).to have_http_status(:not_found)
      post tokens_url, params: { name: 'Laptop' }, headers: json_headers, as: :json
      expect(response).to have_http_status(:not_found)
      delete "#{tokens_url}/#{token.id}", headers: json_headers
      expect(response).to have_http_status(:not_found)
      expect(Escalated::ApiToken.where(kind: 'mcp').count).to eq(1)
    end

    it 'shares no connect page link' do
      expect(shared).not_to have_key('mcp_connect_url')
    end
  end

  describe 'while MCP is on' do
    before { mcp_config(enabled: false) && mcp_on }

    it 'shares the connect page link with agents only' do
      expect(shared['mcp_connect_url']).to eq(page_url)

      as(create(:user))
      expect(shared('/support/customer/tickets')).not_to have_key('mcp_connect_url')
    end

    it "renders the connect page with the endpoint, the agent's MCP tokens and what assistants may do" do
      mine = mcp_kind_token(agent, 'MCP: Laptop')
      Escalated::ApiToken.create_token(agent, 'Admin-made', ['agent'])
      mcp_kind_token(create(:user, :agent), 'MCP: Theirs')

      props = expect_screen(page_url, 'Escalated/Agent/ConnectAiAssistant')['props']

      expect(props).to include('mcp_url' => 'http://www.example.com/support/api/v1/mcp', 'create_url' => tokens_url,
                               'revoke_url_template' => "#{tokens_url}/__ID__",
                               'settings' => { 'allow_customer_replies' => false, 'allow_ticket_updates' => true })
      expect(props['tokens'].length).to eq(1)
      expect(props['tokens'][0]).to include('id' => mine.id, 'name' => 'Laptop', 'last_used_at' => nil)
      expect(props['tokens'][0]).not_to have_key('token')
    end

    it 'creates a token once: an agent MCP token, shown in the answer and never again' do
      post tokens_url, params: { name: '  Claude Code on my laptop ' }, headers: json_headers, as: :json

      expect(response).to have_http_status(:created)
      expect(response.headers['Cache-Control']).to include('no-store')
      body = response.parsed_body
      expect(body).to include('mcp_url' => 'http://www.example.com/support/api/v1/mcp')
      expect(body.dig('token', 'name')).to eq('Claude Code on my laptop')
      plain = body['plain_text_token']
      expect(plain).to match(/\A[0-9a-f]{64}\z/)
      expect(Escalated::ApiToken.find(body.dig('token', 'id'))).to have_attributes(
        name: 'MCP: Claude Code on my laptop', kind: 'mcp', abilities: ['agent'], expires_at: nil,
        token: Digest::SHA256.hexdigest(plain), tokenable_id: agent.id
      )

      # It works on the MCP endpoint as this agent.
      mcp_rpc(plain, 'ping')
      expect(response).to have_http_status(:ok)
    end

    ['', '   ', 'x' * 65, nil, ['Laptop']].each do |name|
      it "needs a name for a new token (#{name.inspect[0, 12]})" do
        post tokens_url, params: { name: name }, headers: json_headers, as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.dig('errors', 'name')).to be_present
        expect(Escalated::ApiToken.count).to eq(0)
      end
    end

    it "revokes the agent's own MCP token, and no other" do
      mine = mcp_kind_token(agent, 'MCP: Laptop')
      theirs = mcp_kind_token(create(:user, :agent), 'MCP: Theirs')
      not_mcp = Escalated::ApiToken.create_token(agent, 'Admin-made', ['agent'])[:token]

      [theirs, not_mcp].each do |token|
        delete "#{tokens_url}/#{token.id}", headers: json_headers
        expect(response).to have_http_status(:not_found)
      end
      delete "#{tokens_url}/#{mine.id}", headers: json_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['message']).to eq('Token revoked.')

      expect(Escalated::ApiToken.where(id: [mine.id, theirs.id, not_mcp.id]).pluck(:id))
        .to contain_exactly(theirs.id, not_mcp.id)
    end

    it 'sends an Inertia revoke back to the page with a 303' do
      mine = mcp_kind_token(agent, 'MCP: Laptop')

      delete "#{tokens_url}/#{mine.id}", headers: { 'X-Inertia' => 'true' }

      expect(response).to have_http_status(:see_other)
      expect(Escalated::ApiToken.exists?(mine.id)).to be(false)
    end

    it 'keeps the connect page from a user without agent access' do
      as(create(:user))

      get page_url
      expect(response).to have_http_status(:redirect)
      post tokens_url, params: { name: 'Laptop' }, headers: json_headers, as: :json
      expect(Escalated::ApiToken.count).to eq(0)
    end
  end

  describe 'Admin > Settings > MCP' do
    before { as(admin) }

    it 'shows the MCP settings with their defaults' do
      mcp_config(enabled: false)

      props = expect_screen('/support/admin/settings/mcp', 'Escalated/Admin/Settings/Mcp')['props']

      expect(props).to include(
        'settings' => { 'mcp_enabled' => false, 'mcp_allow_customer_replies' => false,
                        'mcp_allow_ticket_updates' => true },
        'mcp_url' => 'http://www.example.com/support/api/v1/mcp',
        'connect_url' => page_url,
        'update_url' => '/support/admin/settings/mcp'
      )
    end

    it 'saves the MCP settings to the settings store' do
      inertia_visit(:post, '/support/admin/settings/mcp', {
                      mcp_enabled: true, mcp_allow_customer_replies: true, mcp_allow_ticket_updates: false
                    })

      expect(response).to have_http_status(:redirect)
      expect(flash[:success]).to eq('MCP settings updated.')
      expect(Escalated::EscalatedSetting.get('mcp_enabled')).to eq('1')
      expect(Escalated::EscalatedSetting.get('mcp_allow_customer_replies')).to eq('1')
      expect(Escalated::EscalatedSetting.get('mcp_allow_ticket_updates')).to eq('0')
    end

    it 'validates the MCP settings' do
      inertia_visit(:post, '/support/admin/settings/mcp', { mcp_enabled: 'maybe' })

      expect(response).to have_http_status(:redirect)
      expect(session[:inertia_errors].keys)
        .to contain_exactly('mcp_enabled', 'mcp_allow_customer_replies', 'mcp_allow_ticket_updates')
      expect(Escalated::EscalatedSetting.get('mcp_enabled')).to be_nil
    end

    it 'keeps the MCP settings from agents' do
      as(agent)

      get '/support/admin/settings/mcp'
      expect(response).to have_http_status(:redirect)
      inertia_visit(:post, '/support/admin/settings/mcp', {
                      mcp_enabled: true, mcp_allow_customer_replies: true, mcp_allow_ticket_updates: true
                    })
      expect(Escalated::EscalatedSetting.get('mcp_enabled')).to be_nil
    end

    it 'links the MCP settings page from the main settings page' do
      get '/support/admin/settings'
      props = inertia_page['props']

      expect(props['setting_pages']).to contain_exactly(include('key' => 'mcp', 'url' => '/support/admin/settings/mcp'))
    end
  end
end
