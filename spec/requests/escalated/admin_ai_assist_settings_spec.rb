# frozen_string_literal: true

require 'rails_helper'
require 'escalated/seeds/permissions'

# Admin > Settings > AI assist (docs/ai-assist.md): settings, provider
# connections, Test connection, Fetch models and the usage log. API keys go
# in and never come back out. Mirrors escalated-laravel's
# AdminAiAssistSettingsTest.
RSpec.describe 'Admin AI assist settings', :ai_assist, type: :request do
  let(:admin) { create(:user, :admin, email: 'ai-admin@example.test') }
  let(:signed_in) { { user: admin } }
  let(:key) { 'sk-admin-4b3c2d1e0f9a8877' }
  let(:fields) { { name: 'Renamed', driver: 'openai_compatible', base_url: 'https://api.openai.com/v1', model: 'gpt-new', is_active: true } }

  before do
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user) { signed_in[:user] }
  end

  def admin_connection(attributes = {})
    ai_connection({ api_key: key }.merge(attributes))
  end

  def post_json(path, body)
    post path, params: body, headers: { 'ACCEPT' => 'application/json' }, as: :json
  end

  def session_errors
    session[:inertia_errors] || {}
  end

  it 'declines a provider response above the byte limit' do
    stub_const('Escalated::Ai::HttpDriver::MAX_RESPONSE_BYTES', 8)
    stub_provider(json_answer({ data: [] }))
    expect { Escalated::Ai::OpenAiCompatibleDriver.new.models(admin_connection) }
      .to raise_error(Escalated::Ai::ProviderError, /size limit/)
  end

  it 'renders the page with every setting at its default and no key' do
    connection = admin_connection

    page = expect_screen('/support/admin/settings/ai', 'Escalated/Admin/Settings/AiAssist')
    expect(page['props']['settings']).to eq(
      'ai_enabled' => false, 'ai_default_connection_id' => nil, 'ai_feature_suggest_reply' => true,
      'ai_feature_summarize' => true, 'ai_feature_rewrite' => true, 'ai_instructions' => '',
      'ai_include_internal_notes' => false, 'ai_include_customer_email' => false, 'ai_knowledge_base' => true,
      'ai_max_output_tokens' => 800, 'ai_temperature' => 0.3, 'ai_requests_per_minute' => 10,
      'ai_log_content' => false
    )
    expect(page['props']['connections']).to eq([{
                                                 'id' => connection.id, 'name' => 'OpenAI',
                                                 'driver' => 'openai_compatible',
                                                 'base_url' => 'https://api.openai.com/v1', 'model' => 'gpt-test',
                                                 'is_active' => true, 'api_key_set' => true
                                               }])
    expect(page['props']['drivers']).to eq(%w[openai_compatible anthropic])
    expect(page['props']['usage']).to eq([])
    expect(response.body).not_to include(key)
    expect(response.body).not_to include(connection.read_attribute_before_type_cast(:api_key))
  end

  it 'reads config as the fallback until a setting is saved' do
    allow(Escalated.configuration).to receive(:ai).and_return(requests_per_minute: 25, instructions: 'From config')

    expect(Escalated::Ai::Settings.get('ai_requests_per_minute')).to eq(25)
    expect(Escalated::Ai::Settings.get('ai_instructions')).to eq('From config')

    Escalated::Ai::Settings.save('ai_requests_per_minute' => 5)
    expect(Escalated::Ai::Settings.get('ai_requests_per_minute')).to eq(5)
  end

  it 'reads ESCALATED_AI_ENABLED when nothing is configured or saved' do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('ESCALATED_AI_ENABLED', nil).and_return('true')

    expect(Escalated::Ai::Settings.enabled?).to be(true)
  end

  it 'saves settings' do
    connection = admin_connection

    inertia_visit(:post, '/support/admin/settings/ai', {
                    ai_enabled: true, ai_default_connection_id: connection.id, ai_feature_suggest_reply: true,
                    ai_feature_summarize: false, ai_feature_rewrite: true, ai_instructions: 'Sign off as Support.',
                    ai_include_internal_notes: true, ai_include_customer_email: false, ai_knowledge_base: false,
                    ai_max_output_tokens: 1200, ai_temperature: 0.7, ai_requests_per_minute: 30, ai_log_content: true
                  }, referer: '/support/admin/settings/ai')
    expect(response).to have_http_status(:redirect)
    expect(session_errors).to be_empty
    expect(flash[:success]).to eq('AI assist settings updated.')

    expect(Escalated::Ai::Settings.all).to include(
      'ai_enabled' => true, 'ai_default_connection_id' => connection.id, 'ai_feature_summarize' => false,
      'ai_instructions' => 'Sign off as Support.', 'ai_include_internal_notes' => true,
      'ai_knowledge_base' => false, 'ai_max_output_tokens' => 1200, 'ai_temperature' => 0.7,
      'ai_requests_per_minute' => 30, 'ai_log_content' => true
    )
  end

  it 'refuses to turn AI assist on without an active connection, or with an unknown default' do
    inertia_visit(:post, '/support/admin/settings/ai', { ai_enabled: true })
    expect(session_errors.keys.map(&:to_s)).to eq(['ai_enabled'])
    expect(Escalated::EscalatedSetting.get('ai_enabled')).to be_nil

    inertia_visit(:post, '/support/admin/settings/ai', { ai_default_connection_id: 999 })
    expect(session_errors.keys.map(&:to_s)).to eq(['ai_default_connection_id'])

    inertia_visit(:post, '/support/admin/settings/ai', { ai_temperature: 5, ai_requests_per_minute: 0 })
    expect(session_errors.keys.map(&:to_s)).to contain_exactly('ai_temperature', 'ai_requests_per_minute')

    inertia_visit(:post, '/support/admin/settings/ai', { ai_instructions: 'x' * 5001 })
    expect(session_errors.keys.map(&:to_s)).to eq(['ai_instructions'])
  end

  it 'adds a connection with the key sealed at rest' do
    inertia_visit(:post, '/support/admin/settings/ai/connections', {
                    name: 'OpenRouter', driver: 'openai_compatible', base_url: 'https://openrouter.ai/api/v1/',
                    api_key: key, model: ' openai/gpt-test '
                  })
    expect(response).to have_http_status(:redirect)
    expect(session_errors).to be_empty

    connection = Escalated::AiConnection.sole
    raw = connection.read_attribute_before_type_cast(:api_key)
    expect(connection).to have_attributes(base_url: 'https://openrouter.ai/api/v1', model: 'openai/gpt-test',
                                          is_active: true, api_key: key)
    expect(raw).not_to include(key)
    expect(Escalated::Support::SealedValue.sealed?(raw)).to be(true)
    expect(connection.as_json).not_to have_key('api_key')
  end

  it 'adds a local connection without a key' do
    inertia_visit(:post, '/support/admin/settings/ai/connections', {
                    name: 'Ollama', driver: 'openai_compatible', base_url: 'http://localhost:11434/v1',
                    model: 'llama3.2'
                  })
    expect(session_errors).to be_empty
    expect(Escalated::AiConnection.sole.api_key?).to be(false)
  end

  it 'validates connections' do
    inertia_visit(:post, '/support/admin/settings/ai/connections', {
                    name: '', driver: 'gemini_native', base_url: 'ftp://example.com', model: ''
                  })
    expect(session_errors.keys.map(&:to_s)).to contain_exactly('name', 'driver', 'base_url', 'model')
    expect(Escalated::AiConnection.count).to eq(0)
  end

  it 'keeps the stored key when the edit leaves it blank or masked, and replaces or clears it on request' do
    connection = admin_connection
    path = "/support/admin/settings/ai/connections/#{connection.id}"

    inertia_visit(:put, path, fields.merge(api_key: ''))
    expect(session_errors).to be_empty
    expect(connection.reload).to have_attributes(name: 'Renamed', model: 'gpt-new', api_key: key)

    inertia_visit(:put, path, fields.merge(api_key: '********'))
    expect(connection.reload.api_key).to eq(key)

    inertia_visit(:put, path, fields.merge(api_key: 'sk-new-key'))
    expect(connection.reload.api_key).to eq('sk-new-key')

    inertia_visit(:put, path, fields.merge(clear_api_key: true))
    expect(connection.reload.api_key?).to be(false)
  end

  it 'deletes a connection and clears it as the default' do
    connection = admin_connection
    Escalated::Ai::Settings.save('ai_default_connection_id' => connection.id)

    inertia_visit(:delete, "/support/admin/settings/ai/connections/#{connection.id}")
    expect(response).to have_http_status(:redirect)
    expect(Escalated::AiConnection.count).to eq(0)
    expect(Escalated::Ai::Settings.get('ai_default_connection_id')).to be_nil
  end

  it 'tests a saved connection with a one-line prompt and never returns the key' do
    stub_provider(json_answer({ model: 'gpt-test', choices: [{ message: { content: 'OK' } }] }))
    connection = admin_connection

    post_json('/support/admin/settings/ai/test', { connection_id: connection.id })
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include('ok' => true, 'model' => 'gpt-test')
    expect(response.parsed_body['message']).to match(/\AConnected\. The model answered in \d+ ms\.\z/)
    expect(response.body).not_to include(key)

    expect(ai_requests.last.headers['Authorization']).to eq("Bearer #{key}")
    expect(ai_last_body['messages'][1]['content']).to include('OK')
    expect(ai_last_body['max_completion_tokens']).to eq(200)
    expect(Escalated::AiRequest.count).to eq(0)
  end

  it 'tests unsaved form values, using the saved key when the form leaves it blank' do
    stub_provider(json_answer({ content: [{ type: 'text', text: 'OK' }] }))
    connection = admin_connection(name: 'Anthropic', driver: 'anthropic', base_url: 'https://api.anthropic.com',
                                  model: 'claude-old')

    post_json('/support/admin/settings/ai/test', {
                connection_id: connection.id, driver: 'anthropic', base_url: 'https://api.anthropic.com/v1',
                model: 'claude-test', api_key: ''
              })
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['ok']).to be(true)

    sent = ai_requests.last
    expect(sent.uri.to_s).to eq('https://api.anthropic.com:443/v1/messages')
    expect(sent.headers['X-Api-Key']).to eq(key)
    expect(ai_last_body['model']).to eq('claude-test')

    # The saved connection itself did not change.
    expect(connection.reload.model).to eq('claude-old')
  end

  it 'reports the provider error from a test' do
    stub_provider(json_answer({ error: { message: 'The model `gpt-nope` does not exist' } }, status: 404))

    post_json('/support/admin/settings/ai/test', {
                driver: 'openai_compatible', base_url: 'https://api.openai.com/v1', model: 'gpt-nope', api_key: 'sk-x'
              })
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('ok' => false,
                                       'message' => 'The provider answered 404: The model `gpt-nope` does not exist')
  end

  it 'asks for a model before testing' do
    post_json('/support/admin/settings/ai/test', { driver: 'openai_compatible', base_url: 'https://api.openai.com/v1' })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['message']).to eq('Enter a model first.')
    expect(ai_requests).to be_empty
  end

  it 'fetches the model list from either driver' do
    ids = %w[gpt-b gpt-10 gpt-a gpt-a gpt-9].map { |id| { id: id } }
    stub_provider(json_answer({ data: ids }),
                  url: 'https://api.openai.com/v1/models')
    stub_provider(json_answer({ data: [{ id: 'claude-z', type: 'model' }, { id: 'claude-a', type: 'model' }] }),
                  url: %r{\Ahttps://api\.anthropic\.com/v1/models})
    connection = admin_connection

    post_json('/support/admin/settings/ai/models', { connection_id: connection.id })
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq('models' => %w[gpt-9 gpt-10 gpt-a gpt-b])

    post_json('/support/admin/settings/ai/models', {
                driver: 'anthropic', base_url: 'https://api.anthropic.com', api_key: 'sk-ant-x'
              })
    expect(response.parsed_body).to eq('models' => %w[claude-a claude-z])

    sent = ai_requests.last
    expect(sent.method).to eq(:get)
    expect(sent.uri.to_s).to eq('https://api.anthropic.com:443/v1/models?limit=1000')
    expect(sent.headers).to include('X-Api-Key' => 'sk-ant-x', 'Anthropic-Version' => '2023-06-01')
  end

  it 'answers 422 when the model list cannot be fetched' do
    stub_provider({ status: 502, body: '<html>Bad gateway</html>' })

    post_json('/support/admin/settings/ai/models', { driver: 'openai_compatible', base_url: 'https://example.test/v1' })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['message']).to eq('The provider answered 502.')
  end

  it 'lists the last 100 requests without their content' do
    connection = admin_connection
    agent = create(:user, :agent, name: 'Agent Smith', email: 'ai-smith@example.test')
    101.times do
      Escalated::AiRequest.create!(user_id: agent.id, ai_connection_id: connection.id, feature: 'summarize',
                                   model: 'gpt-test', input_tokens: 10, output_tokens: 5, duration_ms: 400,
                                   status: 'success', prompt: 'PROMPT TEXT', response: 'RESPONSE TEXT')
    end

    get '/support/admin/settings/ai/usage', headers: { 'ACCEPT' => 'application/json' }
    expect(response).to have_http_status(:ok)
    data = response.parsed_body['data']
    expect(data.length).to eq(100)
    expect(data.first).to include('agent' => 'Agent Smith', 'feature' => 'summarize', 'connection' => 'OpenAI',
                                  'model' => 'gpt-test', 'input_tokens' => 10, 'output_tokens' => 5,
                                  'duration_ms' => 400, 'status' => 'success', 'error' => nil)
    expect(response.body).not_to include('PROMPT TEXT')
    expect(response.body).not_to include('RESPONSE TEXT')
  end

  it 'keeps agents out of the admin AI routes' do
    stub_openai
    connection = admin_connection
    signed_in[:user] = create(:user, :agent, email: 'ai-not-admin@example.test')

    get '/support/admin/settings/ai'
    expect(response).to have_http_status(:redirect)
    inertia_visit(:post, '/support/admin/settings/ai', { ai_enabled: true })
    expect(response).to have_http_status(:redirect)
    post_json('/support/admin/settings/ai/test', { connection_id: connection.id })
    expect(response).to have_http_status(:redirect)
    post_json('/support/admin/settings/ai/models', { connection_id: connection.id })
    expect(response).to have_http_status(:redirect)
    get '/support/admin/settings/ai/usage'
    expect(response).to have_http_status(:redirect)

    expect(Escalated::EscalatedSetting.get('ai_enabled')).to be_nil
    expect(ai_requests).to be_empty
  end

  it 'never sends a saved key to a different server without the key being typed again' do
    stub_openai
    connection = admin_connection
    same = { name: 'OpenAI', driver: 'openai_compatible', model: 'gpt-test', is_active: true }
    path = "/support/admin/settings/ai/connections/#{connection.id}"

    post_json('/support/admin/settings/ai/test',
              { connection_id: connection.id, base_url: 'https://attacker.example/v1' })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['message']).to eq('Enter the API key again when you change the server it is sent to.')

    post_json('/support/admin/settings/ai/models',
              { connection_id: connection.id, base_url: 'https://attacker.example/v1' })
    expect(response).to have_http_status(:unprocessable_content)

    inertia_visit(:put, path, same.merge(base_url: 'https://attacker.example/v1'))
    expect(session_errors.keys.map(&:to_s)).to eq(['api_key'])
    expect(connection.reload.base_url).to eq('https://api.openai.com/v1')

    expect(ai_requests).to be_empty
  end

  it 'keeps the key for a new path on the same server, and takes a new key for a new server' do
    connection = admin_connection
    same = { name: 'OpenAI', driver: 'openai_compatible', model: 'gpt-test', is_active: true }
    path = "/support/admin/settings/ai/connections/#{connection.id}"

    inertia_visit(:put, path, same.merge(base_url: 'https://api.openai.com/v2'))
    expect(flash[:success]).to eq('Connection updated.')
    expect(connection.reload.api_key).to eq(key)

    inertia_visit(:put, path, same.merge(base_url: 'https://other.example/v1', api_key: 'sk-other'))
    expect(flash[:success]).to eq('Connection updated.')
    expect(connection.reload.api_key).to eq('sk-other')
  end

  describe 'with roles & permissions on' do
    before do
      Escalated::Seeds::Permissions.seed!
      Escalated.configuration.access = { roles_permissions: true }
    end

    after { Escalated.configuration.access = {} }

    def admin_with(permissions)
      user = create(:user, :admin)
      role = Escalated::Role.create!(name: "AI #{SecureRandom.hex(3)}")
      role.permissions = Escalated::Permission.where(slug: permissions)
      role.users << user
      user
    end

    it 'lets settings.view read the page and usage, and keeps test, models and saving for settings.manage' do
      stub_openai
      connection = admin_connection
      signed_in[:user] = admin_with(%w[settings.view])

      get '/support/admin/settings/ai'
      expect(response).to have_http_status(:ok)
      get '/support/admin/settings/ai/usage', headers: { 'ACCEPT' => 'application/json' }
      expect(response).to have_http_status(:ok)
      post_json('/support/admin/settings/ai/test', { connection_id: connection.id })
      expect(response).to have_http_status(:forbidden)
      post_json('/support/admin/settings/ai/models', { connection_id: connection.id })
      expect(response).to have_http_status(:forbidden)
      inertia_visit(:post, '/support/admin/settings/ai', { ai_temperature: 1 })
      expect(response).to have_http_status(:forbidden)
      expect(ai_requests).to be_empty

      signed_in[:user] = admin_with(%w[settings.view settings.manage])
      post_json('/support/admin/settings/ai/test', { connection_id: connection.id })
      expect(response.parsed_body['ok']).to be(true)
    end
  end
end
