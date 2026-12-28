# frozen_string_literal: true

require 'rails_helper'
require 'cgi'
require 'rotp'

# ADR 2026-10-29-configurable-access-features: two-factor is an install-level
# switch (config.access[:two_factor] / ESCALATED_TWO_FACTOR). Off, enrolment and
# challenge routes answer 404 and nobody is challenged. On, a staff user with a
# confirmed enrolment must pass Auth/TwoFactorChallenge in their session before
# any admin or agent route, and admins can require everyone to enrol.
RSpec.describe 'Two-factor enforcement', type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:challenge) { '/support/two-factor/challenge' }

  before do
    allow(Escalated.configuration).to receive(:notification_channels).and_return([])
    Escalated.configuration.two_factor = { cache_store: cache }
    Escalated::ChecksTwoFactorCode::LOCAL_STORE.clear
  end

  after do
    Escalated.configuration.access = {}
    Escalated.configuration.two_factor = {}
  end

  def turn_on!
    Escalated.configuration.access = { two_factor: true }
  end

  def sign_in_as(user)
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user).and_return(user)
  end

  def enrol(user, recovery = %w[AAAA1111-BBBB2222 CCCC3333-DDDD4444])
    secret = ROTP::Base32.random(20)
    Escalated::TwoFactor.create!(user_id: user.id, secret: secret, recovery_codes: recovery, confirmed_at: Time.current)
    secret
  end

  def code(secret, offset = 0)
    ROTP::TOTP.new(secret).at(Time.now.to_i + (offset * 30))
  end

  def page
    JSON.parse(CGI.unescapeHTML(response.body[%r{data-page="(.+?)"></div>}m, 1]))
  end

  describe 'switched off (the default)' do
    it 'does not challenge an enrolled user and hides the two-factor routes' do
      user = create(:user, :admin)
      enrol(user)
      sign_in_as(user)

      get '/support/agent'
      expect(response).to have_http_status(:ok)
      get '/support/admin/settings/two_factor'
      expect(response).to have_http_status(:not_found)
      post '/support/admin/settings/two_factor/setup'
      expect(response).to have_http_status(:not_found)
      get challenge
      expect(response).to have_http_status(:not_found)
      post challenge, params: { code: '000000' }
      expect(response).to have_http_status(:not_found)
    end

    it 'shares the switch off and ignores the requirement' do
      Escalated::EscalatedSetting.set('two_factor_required', '1')
      sign_in_as(create(:user, :agent))
      get '/support/agent'
      expect(response).to have_http_status(:ok)
      expect(page.dig('props', 'escalated', 'features', 'two_factor')).to be(false)
      expect(page.dig('props', 'escalated', 'two_factor_required')).to be(false)
    end

    it 'cannot be turned on from the settings store' do
      %w[two_factor access.two_factor ESCALATED_TWO_FACTOR].each { |key| Escalated::EscalatedSetting.set(key, '1') }
      user = create(:user, :agent)
      enrol(user)
      sign_in_as(user)
      get '/support/agent'
      expect(response).to have_http_status(:ok)
    end
  end

  describe 'switched on' do
    before { turn_on! }

    it 'sends an enrolled user to the challenge from agent and admin pages' do
      user = create(:user, :admin)
      enrol(user)
      sign_in_as(user)

      get '/support/agent'
      expect(response).to redirect_to(challenge)
      get '/support/admin/departments'
      expect(response).to redirect_to(challenge)
      get '/support/agent/tickets', as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include('two_factor_required' => true)
    end

    it 'renders the shared challenge page with the action to post to' do
      user = create(:user, :agent)
      enrol(user)
      sign_in_as(user)
      get challenge
      expect(response).to have_http_status(:ok)
      expect(page['component']).to eq('Escalated/Auth/TwoFactorChallenge')
      expect(page.dig('props', 'action')).to eq("http://www.example.com#{challenge}")
      expect(page['props']).to have_key('error')
    end

    it 'accepts a valid code and returns to the page asked for' do
      user = create(:user, :agent)
      secret = enrol(user)
      ticket = create(:escalated_ticket)
      sign_in_as(user)

      get "/support/agent/tickets/#{ticket.id}"
      expect(response).to redirect_to(challenge)
      post challenge, params: { code: code(secret) }
      expect(response).to redirect_to("/support/agent/tickets/#{ticket.id}")
      get "/support/agent/tickets/#{ticket.id}"
      expect(response).to have_http_status(:ok)
    end

    it 'refuses a wrong code with a code error' do
      user = create(:user, :agent)
      secret = enrol(user)
      sign_in_as(user)
      wrong = ((code(secret).to_i + 1) % 1_000_000).to_s.rjust(6, '0')

      post challenge, params: { code: wrong }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['errors']).to eq('code' => 'That code is not valid.')
      get '/support/agent'
      expect(response).to redirect_to(challenge)
    end

    it 'refuses a code that was already used, in a new session' do
      user = create(:user, :agent)
      secret = enrol(user)
      once = code(secret)
      sign_in_as(user)

      post challenge, params: { code: once }
      expect(response).to have_http_status(:see_other)

      reset! # a new login: a new browser session
      sign_in_as(user)
      post challenge, params: { code: once }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['errors']).to have_key('code')
    end

    it 'accepts a recovery code once' do
      user = create(:user, :agent)
      enrol(user)
      sign_in_as(user)

      post challenge, params: { recovery_code: 'aaaa1111-bbbb2222' }
      expect(response).to have_http_status(:see_other)
      get '/support/agent'
      expect(response).to have_http_status(:ok)

      reset!
      sign_in_as(user)
      post challenge, params: { recovery_code: 'AAAA1111-BBBB2222' }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['errors']).to have_key('recovery_code')
      expect(Escalated::TwoFactor.find_by(user_id: user.id).recovery_codes).to eq(%w[CCCC3333-DDDD4444])
    end

    it 'refuses a recovery code for a copy read before it was used or the enrolment removed' do
      user = create(:user, :agent)
      enrol(user)
      service = Escalated::Services::TwoFactorService.new
      current, stale = Array.new(2) { Escalated::TwoFactor.find_by(user_id: user.id) }

      expect(service.use_recovery_code(current, 'AAAA1111-BBBB2222')).to be(true)
      expect(service.use_recovery_code(stale, 'AAAA1111-BBBB2222')).to be(false)
      # The caller's copy is up to date without another query for the row.
      expect(current.recovery_codes).to eq(%w[CCCC3333-DDDD4444])
      expect(current).not_to be_changed
      expect(current.reload.recovery_codes).to eq(%w[CCCC3333-DDDD4444])

      current.delete
      expect(service.use_recovery_code(stale, 'CCCC3333-DDDD4444')).to be(false)
    end

    it 'uses a recovery code when the enrolment is removed right afterwards' do
      user = create(:user, :agent)
      enrol(user)
      two_factor = Escalated::TwoFactor.find_by(user_id: user.id)
      allow(two_factor).to receive(:reload).and_raise(ActiveRecord::RecordNotFound)

      expect(Escalated::Services::TwoFactorService.new.use_recovery_code(two_factor, 'AAAA1111-BBBB2222')).to be(true)
    end

    it 'counts per process while the cache store cannot, and still lets a valid code in' do
      freeze_time
      Escalated.configuration.two_factor = { cache_store: ActiveSupport::Cache::NullStore.new }
      user = create(:user, :agent)
      secret = enrol(user)
      sign_in_as(user)

      4.times { post challenge, params: { code: 'abcdef' }, as: :json }
      post challenge, params: { code: code(secret) }
      expect(response).to have_http_status(:see_other)
      post challenge, params: { recovery_code: 'AAAA1111-BBBB2222' }, as: :json
      expect(response).to have_http_status(:too_many_requests)

      travel 1.minute
      post challenge, params: { recovery_code: 'AAAA1111-BBBB2222' }
      expect(response).to have_http_status(:see_other)
    ensure
      travel_back
    end

    it 'keeps the limit when the cache store starts to fail' do
      freeze_time
      store = ActiveSupport::Cache::MemoryStore.new
      Escalated.configuration.two_factor = { cache_store: store }
      user = create(:user, :agent)
      secret = enrol(user)
      sign_in_as(user)

      4.times { post challenge, params: { code: 'abcdef' }, as: :json }
      allow(store).to receive(:increment).and_raise(NotImplementedError)
      post challenge, params: { code: 'abcdef' }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      post challenge, params: { code: code(secret) }
      expect(response).to have_http_status(:too_many_requests)
    ensure
      travel_back
    end

    it 'throttles the verify route' do
      travel_to(Time.zone.local(2026, 11, 5, 10, 0, 0))
      user = create(:user, :agent)
      enrol(user)
      sign_in_as(user)
      5.times { post challenge, params: { code: '000000' }, as: :json }
      post challenge, params: { code: '000000' }, as: :json
      expect(response).to have_http_status(:too_many_requests)
    ensure
      travel_back
    end

    it 'challenges again in a new session (a new login)' do
      user = create(:user, :agent)
      secret = enrol(user)
      sign_in_as(user)
      post challenge, params: { code: code(secret) }
      get '/support/agent'
      expect(response).to have_http_status(:ok)

      reset!
      sign_in_as(user)
      get '/support/agent'
      expect(response).to redirect_to(challenge)
    end

    it 'does not pass a session for one user on to another' do
      first = create(:user, :agent)
      secret = enrol(first)
      second = create(:user, :agent)
      enrol(second)
      sign_in_as(first)
      post challenge, params: { code: code(secret) }

      sign_in_as(second)
      get '/support/agent'
      expect(response).to redirect_to(challenge)
    end

    it 'does not let an unchallenged session switch two-factor off' do
      user = create(:user, :agent)
      enrol(user)
      sign_in_as(user)
      post '/support/admin/settings/two_factor/disable'
      expect(response).to redirect_to(challenge)
      expect(Escalated::TwoFactor.where(user_id: user.id)).to exist
    end

    describe 'turning it off' do
      let(:user) { create(:user, :agent) }
      let!(:secret) { enrol(user) }
      let(:enrolment) { Escalated::TwoFactor.find_by(user_id: user.id) }
      let(:page_path) { '/support/admin/settings/two_factor' }

      # The session has passed the challenge, which is not enough by itself.
      before do
        sign_in_as(user)
        allow(Escalated::Support::TwoFactorSession).to receive(:passed?).and_return(true)
      end

      it 'tells the page that a code is needed' do
        get page_path
        expect(page['props']).to include('enabled' => true, 'disable_requires_code' => true)
      end

      it 'is refused without a code, on both paths' do
        %w[two_factor two-factor].each do |path|
          post "/support/admin/settings/#{path}/disable"
          expect(response).to redirect_to(page_path)
          expect(enrolment).to be_confirmed
        end
        get page_path
        expect(page.dig('props', 'errors')).to eq('code' => 'That code is not valid.')
      end

      it 'is refused with a wrong code or one that is not text' do
        [{ code: 'abcdef' }, { code: ['1'] }, { recovery_code: 'EEEE5555-FFFF6666' },
         { recovery_code: { a: '1' } }].each do |data|
          post "#{page_path}/disable", params: data, as: :json
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body['errors'].keys).to eq([data.keys.first.to_s])
        end
        expect(enrolment.recovery_codes.length).to eq(2)
      end

      it 'takes an authenticator code or a recovery code' do
        post "#{page_path}/disable", params: { code: code(secret) }
        expect(response).to redirect_to(page_path)
        expect(Escalated::TwoFactor.where(user_id: user.id)).not_to exist

        enrol(user)
        post "#{page_path}/disable", params: { recovery_code: 'cccc3333-dddd4444' }
        expect(Escalated::TwoFactor.where(user_id: user.id)).not_to exist
      end

      it 'refuses a code that passed the challenge' do
        once = code(secret)
        post challenge, params: { code: once }
        post "#{page_path}/disable", params: { code: once }, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(enrolment).to be_confirmed
      end

      it 'shares its limit with the challenge' do
        travel_to(Time.zone.local(2026, 11, 5, 10, 0, 0))
        3.times { post challenge, params: { code: 'abcdef' }, as: :json }
        2.times { post "#{page_path}/disable", params: { code: 'abcdef' }, as: :json }
        post "#{page_path}/disable", params: { code: code(secret) }, as: :json
        expect(response).to have_http_status(:too_many_requests)
        expect(enrolment).to be_confirmed
      ensure
        travel_back
      end

      it 'does not read codes from the URL, on both routes' do
        ["#{page_path}/disable", challenge].each do |path|
          post "#{path}?code=#{code(secret)}", as: :json
          expect(response).to have_http_status(:unprocessable_content)
          post "#{path}?recovery_code=AAAA1111-BBBB2222", as: :json
          expect(response).to have_http_status(:unprocessable_content)
        end
        expect(enrolment.last_used_step).to be_nil
        expect(enrolment.recovery_codes.length).to eq(2)
      end

      it 'filters recovery codes from the host log, and leaves its other parameters' do
        env = Rails.application.env_config.merge(Rack::MockRequest.env_for('/x?recovery_code=AAAA&code=promo'))
        expect(ActionDispatch::Request.new(env).filtered_path).to eq('/x?recovery_code=[FILTERED]&code=promo')
      end

      it 'does not use up the code when the removal fails' do
        # rubocop:disable-next RSpec/AnyInstance
        allow_any_instance_of(Escalated::TwoFactor).to receive(:delete).and_raise('stopped')
        post "#{page_path}/disable", params: { recovery_code: 'AAAA1111-BBBB2222' }
        expect(response).to have_http_status(:internal_server_error)
        expect(enrolment.recovery_codes.length).to eq(2)
      end

      it 'keeps the codes out of the request log' do
        logged = []
        log = ->(event) { logged << event.payload[:params].slice('code', 'recovery_code', 'other') }
        ActiveSupport::Notifications.subscribed(log, 'process_action.action_controller') do
          post "#{page_path}/disable", params: { code: 'abcdef', other: 'kept' }
          post challenge, params: { recovery_code: 'EEEE5555-FFFF6666' }
        end
        expect(logged).to eq([{ 'code' => '[FILTERED]', 'other' => 'kept' }, { 'recovery_code' => '[FILTERED]' }])
      end

      it 'removes an unfinished setup without a code' do
        enrolment.update!(confirmed_at: nil)
        post "#{page_path}/disable"
        expect(Escalated::TwoFactor.where(user_id: user.id)).not_to exist
      end
    end

    it 'lets an agent who is not an admin enrol, with the secret sealed at rest' do
      agent = create(:user, :agent)
      sign_in_as(agent)

      get '/support/admin/settings/two_factor'
      expect(response).to have_http_status(:ok)
      expect(page['component']).to eq('Escalated/Admin/Settings/TwoFactor')
      expect(page['props']).to include('enabled' => false, 'pending' => false, 'required' => false)

      post '/support/admin/settings/two_factor/setup'
      enrolment = Escalated::TwoFactor.find_by(user_id: agent.id)
      secret = enrolment.secret
      expect(secret.length).to be >= 32
      expect(enrolment.read_attribute_before_type_cast(:secret)).not_to include(secret)

      post '/support/admin/settings/two_factor/confirm', params: { code: code(secret) }
      expect(enrolment.reload).to be_confirmed
      # Confirming proves the second factor for this session.
      get '/support/agent'
      expect(response).to have_http_status(:ok)
    end

    it 'sends staff without an enrolment to enrol when required, and nowhere else' do
      Escalated.configuration.two_factor = { cache_store: cache, required: true }
      agent = create(:user, :agent)
      sign_in_as(agent)

      get '/support/agent'
      expect(response).to redirect_to('/support/admin/settings/two_factor')
      get '/support/admin/settings/two_factor'
      expect(response).to have_http_status(:ok)
      expect(page.dig('props', 'required')).to be(true)
      expect(page.dig('props', 'escalated', 'two_factor_required')).to be(true)
      post '/support/admin/settings/two_factor/setup'
      expect(Escalated::TwoFactor.where(user_id: agent.id)).to exist
    end

    it 'lets an admin require two-factor at runtime with a partial settings post' do
      Escalated::EscalatedSetting.set('guest_tickets_enabled', '1')
      admin = create(:user, :admin)
      sign_in_as(admin)
      get '/support/agent'
      expect(response).to have_http_status(:ok)

      post '/support/admin/settings', params: { two_factor_required: true }
      expect(Escalated::EscalatedSetting.get('two_factor_required')).to eq('1')
      # Keys the post left out keep their stored value.
      expect(Escalated::EscalatedSetting.get('guest_tickets_enabled')).to eq('1')

      get '/support/agent'
      expect(response).to redirect_to('/support/admin/settings/two_factor')
    end

    it 'does not challenge the token API' do
      user = create(:user, :agent)
      enrol(user)
      token = Escalated::ApiToken.create_token(user, 'two-factor spec')
      get '/support/api/v1/tickets', headers: { 'Authorization' => "Bearer #{token[:plain_text_token]}" }
      expect(response).to have_http_status(:ok)
    end

    it 'reads an enrolment stored before secrets were sealed' do
      user = create(:user, :agent)
      secret = ROTP::Base32.random(20)
      enrolment = Escalated::TwoFactor.create!(user_id: user.id, confirmed_at: Time.current)
      enrolment.update_columns(secret: secret, recovery_codes: ['OLD1-OLD2'])
      sign_in_as(user)

      post challenge, params: { code: code(secret) }
      expect(response).to have_http_status(:see_other)
      get '/support/agent'
      expect(response).to have_http_status(:ok)
    end
  end
end
