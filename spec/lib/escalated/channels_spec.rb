# frozen_string_literal: true

require 'rails_helper'

# The host application supplies ApplicationCable::Channel.
unless defined?(ApplicationCable::Channel)
  module ApplicationCable
    class Channel < ActionCable::Channel::Base; end
  end
end

RSpec.describe 'Escalated Action Cable channels' do # rubocop:disable RSpec/DescribeClass
  let(:agent) { create(:user, :agent, name: 'Alex Agent') }
  let(:requester) { create(:user) }
  let(:ticket) { create(:escalated_ticket, requester: requester) }
  let(:chat) { create(:escalated_chat_session, :active, ticket: ticket, agent: agent) }
  let(:session) { {} }

  before do
    allow(Escalated.configuration).to receive_messages(notification_channels: [], webhook_url: nil)
    Escalated::EscalatedSetting.set('broadcasting_enabled', '1')
  end

  after do
    Escalated.configuration.access = {}
    Escalated.configuration.two_factor = {}
  end

  # A subscription of the user, and what it has transmitted.
  def subscribe(channel, user, **params)
    connection = ActionCable::Channel::ConnectionStub.new(current_user: user)
    request = Struct.new(:session).new(session)
    connection.define_singleton_method(:request) { request }
    connection.singleton_class.send(:private, :request)
    channel.include(ActionCable::Channel::ChannelStub) unless channel < ActionCable::Channel::ChannelStub
    subscription = channel.new(connection, 'test', params.with_indifferent_access)
    handlers = {}
    subscription.define_singleton_method(:stream_from) do |name, *, **, &block|
      streams << name
      handlers[name] = block
    end
    subscription.singleton_class.include(ActionCable::Channel::ChannelStub)
    allow(ActionCable.server).to receive(:broadcast) do |name, payload|
      handlers[name]&.call(JSON.parse(payload.to_json))
    end
    subscription.subscribe_to_channel
    subscription
  end

  def received(subscription)
    subscription.connection.transmissions.filter_map { |sent| sent['message'] }
  end

  it 'gives the requester public replies and ticket state without staff details' do
    subscription = subscribe(Escalated::TicketChannel, requester, ticket_id: ticket.id)

    Escalated::Broadcasting.reply_created(ticket, create(:escalated_reply, ticket: ticket, author: agent,
                                                                           is_internal: true))
    expect(received(subscription)).to be_empty

    Escalated::Broadcasting.reply_created(ticket, create(:escalated_reply, ticket: ticket, author: agent))
    Escalated::Broadcasting.reply_created(ticket, create(:escalated_reply, ticket: ticket, author: requester))
    Escalated::Broadcasting.ticket_assigned(ticket, agent)
    Escalated::Broadcasting.ticket_status_changed(ticket, :open, :closed)

    staff_reply, own_reply, assigned, status = received(subscription).pluck('data')
    expect(staff_reply['author']).to eq('id' => nil, 'name' => 'Alex Agent')
    expect(own_reply['author']['id']).to eq(requester.id)
    expect(assigned.keys).to match_array(%w[id reference subject status priority])
    expect(status).to include('old_status' => 'open', 'new_status' => 'closed')
  end

  it 'keeps an internal note and staff ids off the visitor side of a chat' do
    chat
    visitor = subscribe(Escalated::ChatChannel, nil, ticket_id: ticket.id, session: chat.customer_session_id)

    Escalated::Services::ChatSessionService.send_message(chat, body: 'secret', author: agent, is_internal: true)
    Escalated::Services::ChatSessionService.send_message(chat, body: 'Hello', author: agent)
    Escalated::Broadcasting.chat_assigned(ticket, chat, agent.id)

    message, assigned = received(visitor).pluck('data')
    expect(message).to include('body' => 'Hello', 'author' => { 'id' => nil, 'name' => 'Alex Agent' })
    expect(message).not_to have_key('customer_session_id')
    expect(assigned).not_to have_key('agent_id')
  end

  it 'refuses a visitor who does not hold the chat session' do
    [{}, { session: 'guess' }].each do |params|
      visitor = subscribe(Escalated::ChatChannel, nil, ticket_id: ticket.id, **params)
      expect(visitor.send(:subscription_rejected?)).to be_truthy
    end
  end

  it 'gives staff the whole message, internal notes included' do
    subscription = subscribe(Escalated::ChatChannel, agent, ticket_id: ticket.id)

    Escalated::Services::ChatSessionService.send_message(chat, body: 'secret', author: agent, is_internal: true)

    expect(received(subscription).last['data']).to include('body' => 'secret', 'author' => include('id' => agent.id))
  end

  it 'names no staff member by email address' do
    message = { event: 'reply_created', data: { author: { id: 1, name: 'agent@example.com' } } }
    message[:data][:author][:id] = requester.id + 1

    expect(Escalated::Broadcasting.for_requester(message,
                                                 requester)['data']['author']).to eq('id' => nil, 'name' => nil)
  end

  it 'passes an event of the host on unchanged' do
    message = { 'event' => 'shop.order_shipped', 'data' => { 'order' => 5 } }

    [message, 'refresh', [1, 2]].each do |sent|
      expect(Escalated::Broadcasting.for_requester(sent, requester)).to eq(sent)
    end
  end

  describe 'two-factor' do
    let(:channels) do
      [[Escalated::AgentChannel, {}], [Escalated::TicketChannel, { ticket_id: ticket.id }],
       [Escalated::ChatChannel, { ticket_id: ticket.id }]]
    end

    def rejected(user)
      channels.map { |channel, params| subscribe(channel, user, **params).send(:subscription_rejected?) ? true : false }
    end

    it 'keeps staff off every channel until their session has passed it' do
      Escalated.configuration.access = { two_factor: true }
      expect(rejected(agent)).to eq([false, false, false])

      Escalated.configuration.two_factor = { required: true }
      expect(rejected(agent)).to eq([true, true, true])

      Escalated.configuration.two_factor = {}
      Escalated::TwoFactor.create!(user_id: agent.id, secret: 'A' * 32, recovery_codes: [], confirmed_at: Time.current)
      expect(rejected(agent)).to eq([true, true, true])

      Escalated::Support::TwoFactorSession.mark_passed(session, agent)
      expect(rejected(agent)).to eq([false, false, false])
    end

    it 'does not stop the requester' do
      Escalated.configuration.access = { two_factor: true }
      Escalated.configuration.two_factor = { required: true }

      expect(rejected(requester)).to eq([true, false, false])
    end
  end
end
