# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::Services::ChatSessionService do
  let(:agent) { create(:user, :agent) }
  let(:agent_profile) { create(:escalated_agent_profile, user: agent, chat_status: 'online') }

  before do
    allow(Escalated.configuration).to receive_messages(notification_channels: [], webhook_url: nil)
  end

  describe '.start_chat' do
    let(:params) do
      {
        subject: 'Help with billing',
        message: 'I need help with my invoice',
        name: 'John Doe',
        email: 'john@example.com',
        session_id: 'abc123'
      }
    end

    it 'creates a ticket with chat channel' do
      result = described_class.start_chat(params)
      expect(result[:ticket]).to be_a(Escalated::Ticket)
      expect(result[:ticket].channel).to eq('chat')
      expect(result[:ticket]).to be_persisted
    end

    it 'creates a chat session in waiting state' do
      result = described_class.start_chat(params)
      expect(result[:session]).to be_a(Escalated::ChatSession)
      expect(result[:session].status).to eq('waiting')
      # A caller-supplied session_id is ignored: the token is always random,
      # and only its hash is stored.
      expect(result[:session].visitor_token).to match(/\A\h{32}\z/)
      expect(result[:session].customer_session_id)
        .to eq(Escalated::ChatSession.digest(result[:session].visitor_token))
      expect(result[:session].customer_token_expires_at).to be > 23.hours.from_now
    end

    it 'sets ticket metadata with chat source' do
      result = described_class.start_chat(params)
      expect(result[:ticket].metadata).to include('source' => 'chat')
    end

    it 'auto-assigns when an agent is available' do
      agent_profile # ensure agent profile exists
      result = described_class.start_chat(params)
      expect(result[:session].reload.agent_id).to eq(agent.id)
      expect(result[:session].status).to eq('active')
    end

    it 'stays in waiting when no agent available' do
      result = described_class.start_chat(params)
      # No agent profile with online status exists
      expect(result[:session].status).to eq('waiting')
    end
  end

  describe '.assign_agent' do
    let(:session) { create(:escalated_chat_session, :waiting) }

    it 'assigns the agent to the session' do
      described_class.assign_agent(session, agent.id)
      session.reload
      expect(session.agent_id).to eq(agent.id)
      expect(session.status).to eq('active')
      expect(session.started_at).to be_present
    end

    it 'updates the ticket assignee' do
      described_class.assign_agent(session, agent.id)
      expect(session.ticket.reload.assigned_to).to eq(agent.id)
    end

    it 'sets the ticket status to in_progress' do
      described_class.assign_agent(session, agent.id)
      expect(session.ticket.reload.status).to eq('in_progress')
    end
  end

  it 'refuses an agent who cannot see the department the ticket was just moved to' do
    allow(Escalated.configuration).to receive(:visibility).and_return('department')
    own, other = create_list(:escalated_department, 2)
    own.agents << agent
    session = create(:escalated_chat_session, :waiting)
    session.ticket.update!(department_id: own.id)
    Escalated::Ticket.where(id: session.ticket_id).update_all(department_id: other.id)

    expect { described_class.assign_agent(session, agent.id, only_waiting: true) }.to raise_error(ArgumentError)
    expect(session.reload).to be_waiting
  end

  describe '.end_chat' do
    let(:session) { create(:escalated_chat_session, :active, agent: agent) }

    it 'ends the session' do
      described_class.end_chat(session)
      session.reload
      expect(session.status).to eq('ended')
      expect(session.ended_at).to be_present
    end

    it 'resolves the ticket' do
      described_class.end_chat(session)
      ticket = session.ticket.reload
      expect(ticket.status).to eq('resolved')
      expect(ticket.resolved_at).to be_present
      expect(ticket.chat_ended_at).to be_present
    end
  end

  describe '.transfer_chat' do
    let(:new_agent) { create(:user, :agent) }
    let(:session) { create(:escalated_chat_session, :active, agent: agent) }

    it 'transfers to the new agent' do
      described_class.transfer_chat(session, new_agent.id)
      session.reload
      expect(session.agent_id).to eq(new_agent.id)
      expect(session.status).to eq('active')
    end

    it 'updates the ticket assignee' do
      described_class.transfer_chat(session, new_agent.id)
      expect(session.ticket.reload.assigned_to).to eq(new_agent.id)
    end

    it 'checks the agent against the department the chat goes to' do
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      own, other = create_list(:escalated_department, 2)
      own.agents << agent
      other.agents << new_agent
      session.ticket.update!(department_id: own.id)

      expect { described_class.transfer_chat(session, agent.id, department_id: other.id) }
        .to raise_error(ArgumentError)
      expect(session.ticket.reload.department_id).to eq(own.id)

      described_class.transfer_chat(session, new_agent.id, department_id: other.id)
      expect(session.reload.agent_id).to eq(new_agent.id)
      expect(session.ticket.reload).to have_attributes(department_id: other.id, assigned_to: new_agent.id)
    end

    it 'requeues the chat and unassigns its ticket together or not at all' do
      allow(session.ticket).to receive(:update!).and_wrap_original do |original, attributes|
        raise ActiveRecord::Deadlocked if attributes.key?(:assigned_to)

        original.call(attributes)
      end

      expect { described_class.transfer_chat(session, department_id: create(:escalated_department).id) }
        .to raise_error(ActiveRecord::Deadlocked)
      expect(session.reload).to have_attributes(agent_id: agent.id, status: 'active')
    end

    it 'announces the ticket of a chat routed to a department its agent cannot see' do
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      own, other = create_list(:escalated_department, 2)
      own.agents << agent
      other.agents << new_agent
      create(:escalated_agent_profile, user: new_agent, chat_status: 'online')
      session.ticket.update!(department_id: own.id)
      assigned = []
      allow(Escalated::Services::NotificationService).to receive(:dispatch) do |event, payload|
        assigned << payload[:ticket] if event == :chat_assigned
      end

      Escalated::TicketAccess.with_actor(agent) do
        described_class.transfer_chat(session, department_id: other.id)
      end

      expect(session.agent_id).to eq(new_agent.id)
      expect(assigned).to eq([session.ticket])
      expect(assigned).to all(be_present)
    end
  end

  describe '.send_message' do
    let(:session) { create(:escalated_chat_session, :active, agent: agent) }

    it 'creates a reply on the ticket' do
      reply = described_class.send_message(session, body: 'Hello!', author: agent)
      expect(reply).to be_a(Escalated::Reply)
      expect(reply.body).to eq('Hello!')
      expect(reply.ticket).to eq(session.ticket)
    end

    it 'creates an internal reply when specified' do
      reply = described_class.send_message(session, body: 'Internal note', author: agent, is_internal: true)
      expect(reply.is_internal).to be(true)
    end
  end

  describe '.update_typing' do
    let(:session) { create(:escalated_chat_session, :active, agent: agent) }

    it 'updates agent typing timestamp' do
      described_class.update_typing(session, is_agent: true)
      expect(session.reload.agent_typing_at).to be_present
    end

    it 'updates customer typing timestamp' do
      described_class.update_typing(session, is_agent: false)
      expect(session.reload.customer_typing_at).to be_present
    end
  end

  describe '.rate_chat' do
    let(:session) { create(:escalated_chat_session, :ended) }

    it 'sets the rating' do
      described_class.rate_chat(session, rating: 5, comment: 'Excellent!')
      session.reload
      expect(session.rating).to eq(5)
      expect(session.rating_comment).to eq('Excellent!')
    end
  end
end
