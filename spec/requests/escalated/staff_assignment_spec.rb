# frozen_string_literal: true

require 'rails_helper'
require 'escalated/seeds/permissions'

# Tickets and chats go only to staff, and a waiting chat to one agent.
RSpec.describe 'Assigning tickets and chats', type: :request do
  let(:admin) { create(:user, :admin) }
  let(:customer) { create(:user) }
  let(:ticket) { create(:escalated_ticket) }

  before do
    allow(Escalated.configuration).to receive_messages(notification_channels: [], webhook_url: nil)
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user).and_return(admin)
  end

  after { Escalated.configuration.access = {} }

  %w[admin agent].each do |panel|
    it "refuses a customer as the assignee in the #{panel} panel" do
      path = "/support/#{panel}/tickets/#{ticket.reference}/assign"

      post path, params: { agent_id: customer.id }
      expect(response).to have_http_status(:redirect)
      expect(ticket.reload.assigned_to).to be_nil

      post path, params: { agent_id: customer.id }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['errors']).to have_key('agent_id')

      post path, params: { agent_id: admin.id }
      expect(ticket.reload.assigned_to).to eq(admin.id)
    end
  end

  it 'refuses a customer in a bulk assignment' do
    post '/support/admin/tickets/bulk', params: { ticket_ids: [ticket.id], action: 'assign', value: customer.id }
    expect(ticket.reload.assigned_to).to be_nil
  end

  it 'refuses to transfer a chat to a customer' do
    session = create(:escalated_chat_session, :active, agent: admin)
    post "/support/admin/chat/#{session.id}/transfer", params: { agent_id: customer.id }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(session.reload.agent_id).to eq(admin.id)
  end

  it 'gives a chat that two agents accept to the first' do
    first = create(:user, :agent)
    session = create(:escalated_chat_session, :waiting)
    # The other agent gets the chat after this request has read it.
    service = Escalated::Services::ChatSessionService
    allow(service).to receive(:assign_agent).and_wrap_original do |original, chat, id, **options|
      Escalated::ChatSession.where(id: chat.id).update_all(agent_id: first.id, status: 'active')
      original.call(chat, id, **options)
    end

    post "/support/admin/chat/#{session.id}/accept", as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['error']).to eq('Chat is not in waiting state')
    expect(session.reload.agent_id).to eq(first.id)
  end

  it 'answers 403 to a macro with an action the user may not take' do
    Escalated::Seeds::Permissions.seed!
    Escalated.configuration.access = { roles_permissions: true }
    role = Escalated::Role.create!(name: 'Macros only')
    role.permissions = Escalated::Permission.where(slug: %w[macro.view ticket.edit])
    role.users << admin
    macro = Escalated::Macro.create!(name: 'Reply', actions: [{ type: 'reply', value: 'Hi' }], is_shared: true,
                                     created_by: admin.id)

    post "/support/admin/tickets/#{ticket.reference}/macro", params: { macro_id: macro.id }
    expect(response).to have_http_status(:forbidden)
    expect(ticket.replies.count).to eq(0)
  end
end
