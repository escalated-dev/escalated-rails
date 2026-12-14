# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Browser extension consent', type: :request do
  include EmbedHelpers

  let(:agent) { create(:user, :agent) }
  let(:page) { '/support/agent/connect-extension' }
  let(:list) { '/support/agent/browser-extensions' }
  let(:uri) { "https://#{'a' * 32}.chromiumapp.org/" }
  let(:verifier) { 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk' }
  let(:details) do
    { redirect_uri: uri, state: 'state', client_name: 'x' * 75, code_challenge_method: 'S256',
      code_challenge: 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM' }
  end

  before do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    sign_in_as(agent)
  end

  def approve
    post "#{page}/approve", params: details
    expect(response.location).to start_with("#{uri}?")
    Rack::Utils.parse_query(URI.parse(response.location).query).fetch('code')
  end

  def exchange(code, **overrides)
    post '/support/api/v1/auth/exchange',
         params: { code: code, code_verifier: verifier, redirect_uri: uri }.merge(overrides), as: :json
  end

  it 'returns public discovery with the host mount and no version for an invalid token' do
    get '/support/api/v1/meta', headers: { 'Authorization' => 'Bearer expired' }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include('backend' => 'rails', 'connect_url' => "http://www.example.com#{page}",
                                            'web_url_template' => 'http://www.example.com/support/agent/tickets/{reference}')
    expect(response.parsed_body).not_to have_key('backend_version')
    expect(response.headers['Cache-Control']).to include('no-store')
    expect(response.headers['Vary']).to include('Authorization')
  end

  it 'requires explicit consent and renders the extension identifier' do
    get page, params: details
    expect(inertia_page['component']).to eq('Escalated/Agent/ConnectExtension')
    expect(inertia_page['props']).to include('extension_id' => 'a' * 32, 'client_name' => 'x' * 64)
    expect(response.headers['X-Frame-Options']).to eq('DENY')
    post "#{page}/deny", params: details, headers: { 'X-Inertia' => 'true' }
    expect(response).to have_http_status(:conflict)
    expect(response.headers['X-Inertia-Location']).to eq("#{uri}?error=access_denied&state=state")
    expect(Escalated::ExtensionCode.count).to eq(0)
  end

  it 'rejects invalid callbacks before login or a second factor and refuses nonstaff' do
    sign_in_as(nil)
    ["#{uri}\n", "#{uri}?a", "https://user@#{uri.delete_prefix('https://')}"].each do |bad|
      get page, params: details.merge(redirect_uri: bad)
      expect(response).to have_http_status(:bad_request)
      expect(response.headers['Content-Security-Policy']).to eq("frame-ancestors 'none'")
    end
    get page, params: details
    expect(Rack::Utils.parse_query(URI.parse(response.location).query)['return_to']).to include(page, 'state=state')
    sign_in_as(create(:user))
    post "#{page}/approve", params: details
    expect(response).to have_http_status(:forbidden)
  end

  it 'serves the advertised macro path through the existing ticket action' do
    route = Rails.application.routes.recognize_path('/support/api/v1/tickets/REF/macro', method: :post)
    expect(route).to include(controller: 'escalated/api/v1/tickets', action: 'apply_macro', reference: 'REF')
  end

  it 'refuses consent without CSRF protection' do
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    post "#{page}/approve", params: details
    expect(response).to have_http_status(:forbidden)
    expect(Escalated::ExtensionCode.count).to eq(0)
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  it 'checks staff membership again after approval' do
    code = approve
    agent.update!(is_agent: false, role: 'customer')
    exchange(code)
    expect(response).to have_http_status(:bad_request)
    expect(Escalated::ApiToken.count).to eq(0)
  end

  it 'issues an agent token once and revokes it on replay' do
    code = approve
    exchange(code, code_verifier: nil)
    expect(response).to have_http_status(:unprocessable_content)
    exchange(code)
    expect(response).to have_http_status(:ok)
    bearer = response.parsed_body.fetch('token')
    token = Escalated::ApiToken.find_by!(token: Digest::SHA256.hexdigest(bearer))
    expect(token).to have_attributes(kind: 'browser_extension', extension_id: 'a' * 32, abilities: ['agent'],
                                     name: "Browser extension (#{'x' * 64})")
    get '/support/api/v1/meta', headers: { 'Authorization' => "Bearer #{bearer}" }
    expect(response.parsed_body).to have_key('backend_version')
    exchange(code)
    expect(response).to have_http_status(:bad_request)
    expect(Escalated::ApiToken.exists?(token.id)).to be(false)
  end

  it 'consumes wrong verifiers and enforces expiry and the exchange quota' do
    code = approve
    exchange(code, code_verifier: 'x' * 43)
    expect(response).to have_http_status(:bad_request)
    exchange(code)
    expect(response).to have_http_status(:bad_request)
    code = approve
    Escalated::ExtensionCode.order(:id).last.update!(expires_at: 1.second.ago)
    exchange(code)
    expect(response).to have_http_status(:bad_request)
    8.times { exchange('unknown') }
    expect(response).to have_http_status(:too_many_requests)
    expect(response.headers['Retry-After']).to be_present
  end

  it 'only lets the owner manage extension tokens and permits bearer self-revocation' do
    exchange(approve)
    bearer = response.parsed_body.fetch('token')
    token = Escalated::ApiToken.find_by!(token: Digest::SHA256.hexdigest(bearer))
    get list
    expect(inertia_page['props']['tokens'].pluck('id')).to eq([token.id])
    sign_in_as(create(:user, :agent))
    delete "#{list}/#{token.id}"
    expect(response).to have_http_status(:not_found)
    post '/support/api/v1/auth/revoke', headers: { 'Authorization' => "Bearer #{bearer}" }
    expect(response).to have_http_status(:no_content)
    expect(Escalated::ApiToken.exists?(token.id)).to be(false)
  end
end
