# frozen_string_literal: true

require 'rails_helper'

# The agent reply, reopen and quoted-history options on the admin Settings
# page: stored in Escalated::EscalatedSetting, config as the fallback.
RSpec.describe 'Admin reply-by-email settings', type: :request do
  let(:admin) { create(:user, :admin, email: 'admin-replies@example.test') }
  let(:agent_reply_keys) do
    %w[agent_replies_enabled agent_replies_require_authentication agent_replies_allowed_domains
       agent_replies_notify_on_rejection agent_replies_trusted_authserv_ids]
  end
  let(:reply_handling_keys) { %w[reopen_on_requester_reply reopen_on_agent_reply strip_quoted_requester_replies] }
  let(:settings) { Escalated::Support::InboundEmailSettings }

  before do
    allow_any_instance_of(Escalated::ApplicationController) # rubocop:disable RSpec/AnyInstance
      .to receive(:current_user).and_return(admin)
    allow(Escalated.configuration).to receive(:email_inbound_secret).and_return('test-secret')
  end

  def props
    inertia_page['props']
  end

  def stored(key)
    Escalated::EscalatedSetting.get(key)
  end

  it 'shows the options with config values until an admin saves them' do
    allow(Escalated.configuration).to receive_messages(
      agent_replies: { enabled: true, allowed_domains: ['Example.com', 'corp.example.net'],
                       trusted_authserv_ids: ['mx.example.com'] },
      reopen_on_reply: { requester: 'resolved_only' }
    )

    get '/support/admin/settings'

    expect(response).to have_http_status(:ok)
    expect(props['settings']).to include(
      'agent_replies_enabled' => true,
      'agent_replies_require_authentication' => true,
      'agent_replies_allowed_domains' => 'example.com, corp.example.net',
      'agent_replies_notify_on_rejection' => true,
      'agent_replies_trusted_authserv_ids' => 'mx.example.com',
      'reopen_on_requester_reply' => 'resolved_only',
      'reopen_on_agent_reply' => 'never',
      'strip_quoted_requester_replies' => false
    )
  end

  it 'lists the options in supported_settings next to the ones the page already saved' do
    get '/support/admin/settings'

    expect(props['agent_replies_notice']).to be_nil
    expect(props['supported_settings']).to include(*agent_reply_keys, *reply_handling_keys)
    expect(props['supported_settings']).to include('guest_tickets_enabled', 'inbound_email_adapter', 'imap_password',
                                                   'widget_allowed_origins', 'chat_enabled')
  end

  it 'saves the options, and the saved values win over config' do
    allow(Escalated.configuration).to receive(:agent_replies).and_return({ enabled: false })

    post '/support/admin/settings', params: {
      agent_replies_enabled: true, agent_replies_require_authentication: false,
      agent_replies_allowed_domains: " Example.com;\ncorp.example.net ", agent_replies_notify_on_rejection: false,
      agent_replies_trusted_authserv_ids: 'MX.Example.com,  mx2.example.com',
      reopen_on_requester_reply: 'never', reopen_on_agent_reply: 'resolved_only', strip_quoted_requester_replies: true
    }, as: :json

    expect(response).to redirect_to('/support/admin/settings')
    expect(stored('agent_replies_allowed_domains')).to eq('example.com, corp.example.net')
    expect(stored('agent_replies_trusted_authserv_ids')).to eq('mx.example.com, mx2.example.com')
    expect(settings.agent_replies_enabled?).to be(true)
    expect(settings.agent_replies_require_authentication?).to be(false)
    expect(settings.agent_replies_notify_on_rejection?).to be(false)
    expect(settings.agent_replies_allowed_domains).to eq(%w[example.com corp.example.net])
    expect(settings.trusted_authserv_ids).to eq(%w[mx.example.com mx2.example.com])
    expect([settings.reopen_on_reply(:requester), settings.reopen_on_reply(:agent)]).to eq(%w[never resolved_only])
    expect(settings.strip_quoted_requester_replies?).to be(true)
  end

  it 'refuses an unknown reopen value or a malformed domain, and saves nothing' do
    inertia_visit(:post, '/support/admin/settings', {
                    reopen_on_agent_reply: 'sometimes',
                    agent_replies_allowed_domains: 'example.com, not a domain',
                    agent_replies_trusted_authserv_ids: 'mx.example.com, mx/evil',
                    show_powered_by: false
                  }, referer: '/support/admin/settings')

    expect(response).to redirect_to('/support/admin/settings')
    expect(session[:inertia_errors].keys.map(&:to_s)).to contain_exactly(
      'reopen_on_agent_reply', 'agent_replies_allowed_domains', 'agent_replies_trusted_authserv_ids'
    )
    expect(Escalated::EscalatedSetting.get('reopen_on_agent_reply')).to be_nil
    expect(Escalated::EscalatedSetting.get('show_powered_by')).to be_nil
  end

  it 'leaves the options alone when the form does not send them' do
    Escalated::EscalatedSetting.set('agent_replies_enabled', '1')

    post '/support/admin/settings', params: { show_powered_by: false }, as: :json

    expect(settings.agent_replies_enabled?).to be(true)
    expect(Escalated::EscalatedSetting.get('reopen_on_agent_reply')).to be_nil
  end

  it 'hides the agent reply switches and explains why when no inbound secret is set' do
    allow(Escalated.configuration).to receive(:email_inbound_secret).and_return(nil)

    get '/support/admin/settings'

    expect(props['agent_replies_notice']).to include('ESCALATED_EMAIL_INBOUND_SECRET')
    expect(props['supported_settings']).not_to include(*agent_reply_keys)
    expect(props['supported_settings']).to include(*reply_handling_keys)
  end
end
