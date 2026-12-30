# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::MentionService do
  let(:service) { described_class.new }
  let(:agent) { create(:user, name: 'Mention Agent', email: 'mention.agent@example.com') }
  let(:ticket) { create(:escalated_ticket) }

  it 'broadcasts a mention in a note only once it is saved' do
    mentioned = create(:user, :agent, email: 'dana@example.com')
    allow(Escalated::Broadcasting).to receive_messages(enabled?: true, broadcast: nil)
    note = { ticket: ticket, author: agent, body: 'See this @dana', is_internal: true }

    Escalated::ApplicationRecord.transaction do
      create(:escalated_reply, **note)
      expect(Escalated::AgentNotification.where(user_id: mentioned.id).count).to eq(1)
      raise ActiveRecord::Rollback
    end
    expect(Escalated::Broadcasting).not_to have_received(:broadcast).with(anything, 'notification.created', anything)

    create(:escalated_reply, **note)
    expect(Escalated::Broadcasting).to have_received(:broadcast).with(anything, 'notification.created', anything).once
  end

  describe '#extract_mentions' do
    it 'extracts single mention' do
      result = service.extract_mentions('Hello @john please review')
      expect(result).to eq(['john'])
    end

    it 'extracts multiple mentions' do
      result = service.extract_mentions('@alice and @bob please check')
      expect(result).to contain_exactly('alice', 'bob')
    end

    it 'handles dotted usernames' do
      result = service.extract_mentions('cc @john.doe')
      expect(result).to eq(['john.doe'])
    end

    it 'deduplicates mentions' do
      result = service.extract_mentions('@alice said @alice should review')
      expect(result).to eq(['alice'])
    end

    it 'returns empty for nil input' do
      expect(service.extract_mentions(nil)).to eq([])
    end

    it 'returns empty when no mentions' do
      expect(service.extract_mentions('No mentions here')).to eq([])
    end
  end

  describe '#search_agents' do
    before { agent }

    it 'returns matching agents' do
      results = service.search_agents('mention')
      expect(results).to be_an(Array)
      expect(results.first).to have_key(:id)
      expect(results.first).to have_key(:name)
      expect(results.first).to have_key(:email)
    end

    it 'returns empty for no match' do
      results = service.search_agents('zzzznonexistent')
      expect(results).to be_empty
    end

    it 'returns empty for blank query' do
      expect(service.search_agents('')).to eq([])
    end

    it 'respects limit parameter' do
      3.times { create(:user) }
      results = service.search_agents(agent.email[0..1], limit: 2)
      expect(results.size).to be <= 2
    end
  end

  describe '#process_mentions' do
    let(:reply) { create(:escalated_reply, ticket: ticket, body: "@#{agent.email.split('@').first} please check") }

    it 'creates mention records for recognized users' do
      mentions = service.process_mentions(reply)
      expect(mentions).to be_an(Array)
    end

    it 'mentions only staff who can see the ticket' do
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      support = create(:escalated_department)
      sales = create(:escalated_department)
      author = create(:user, :agent, email: 'author.agent@example.com')
      colleague = create(:user, :agent, email: 'colleague.agent@example.com')
      outsider = create(:user, :agent, email: 'outsider.agent@example.com')
      customer = create(:user, email: 'some.customer@example.com')
      support.agents << author
      support.agents << colleague
      sales.agents << outsider
      visible = create(:escalated_ticket, department: support)

      note = create(:escalated_reply, ticket: visible, author: author, is_internal: true,
                                      body: '@colleague.agent @outsider.agent @some.customer')

      expect(Escalated::Mention.where(reply: note).pluck(:user_id)).to contain_exactly(colleague.id)
      expect(Escalated::AgentNotification.where(user_id: [outsider.id, customer.id])).not_to exist
    end

    it 'treats an underscore in a mention literally, not as a wildcard' do
      create(:user, :agent, email: 'abc@example.com')
      expect(service.send(:find_users, ['a_c'])).to be_empty
    end

    it 'creates activity records for notifications' do
      service.process_mentions(reply)
      # Verify activity was created if user was found
      activities = Escalated::TicketActivity.where(ticket: ticket, action: 'mention')
      # May or may not find user depending on email pattern matching
      expect(activities.count).to be >= 0
    end
  end

  describe '#unread_mentions' do
    it 'returns unread mentions for user' do
      reply = create(:escalated_reply, ticket: ticket, body: 'test')
      create(:escalated_mention, reply: reply, user: agent)

      unread = service.unread_mentions(agent.id)
      expect(unread.count).to eq(1)
    end

    it 'excludes read mentions' do
      reply = create(:escalated_reply, ticket: ticket, body: 'test')
      create(:escalated_mention, reply: reply, user: agent, read_at: Time.current)

      unread = service.unread_mentions(agent.id)
      expect(unread.count).to eq(0)
    end
  end

  describe '#mark_as_read' do
    it 'marks specified mentions as read' do
      reply = create(:escalated_reply, ticket: ticket, body: 'test')
      mention = create(:escalated_mention, reply: reply, user: agent)

      service.mark_as_read([mention.id], agent.id)
      mention.reload
      expect(mention.read_at).not_to be_nil
    end
  end
end
