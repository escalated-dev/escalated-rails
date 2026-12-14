# frozen_string_literal: true

require 'rails_helper'

# The MCP tools (docs/mcp.md): what tools/list offers, and each tool's happy
# path, permission failures and visibility. Mirrors escalated-laravel's
# McpToolsTest.
RSpec.describe 'MCP tools', :mcp, type: :request do
  let(:agent) { create(:user, :agent, name: 'Agent') }
  let(:token) { mcp_token(agent) }

  before { allow(Escalated.configuration).to receive(:notification_channels).and_return([]) }

  def tool_names
    mcp_rpc(token, 'tools/list')
    expect(response).to have_http_status(:ok)
    mcp_json.dig('result', 'tools').pluck('name')
  end

  def text(result)
    result['content'][0]['text']
  end

  def data(result)
    result['structuredContent']
  end

  def refs(arguments = {})
    data(mcp_tool(token, 'list_tickets', arguments))['tickets'].pluck('reference')
  end

  # Turn roles & permissions on and give the agent a role with exactly these permissions.
  def only_permissions(slugs)
    require 'escalated/seeds/permissions'
    Escalated::Seeds::Permissions.seed!
    Escalated.configuration.access = { roles_permissions: true }
    role = Escalated::Role.create!(name: "MCP test #{SecureRandom.hex(3)}")
    role.permissions = Escalated::Permission.where(slug: slugs)
    role.users << agent
  end

  def allow_replies
    Escalated::EscalatedSetting.set('mcp_allow_customer_replies', '1')
  end

  after { Escalated.configuration.access = {} }

  context 'when the host denies closing tickets' do
    before do
      restricted = Class.new(Escalated::TicketPolicy) do
        def close? = false
      end
      stub_const('Escalated::TicketPolicy', restricted)
    end

    it 'honors the host close policy in MCP with roles off' do
      ticket = create(:escalated_ticket, status: :open)
      result = mcp_tool(token, 'update_ticket', { reference: ticket.reference, status: 'resolved', assign_to_me: true })
      expect(result['isError']).to be(true)
      expect(ticket.reload.status).to eq('open')
      expect(ticket.assigned_to).to be_nil
    end

    it 'honors the host close policy in REST with roles off' do
      ticket = create(:escalated_ticket, status: :open)
      key = Escalated::ApiToken.create_token(agent, 'policy')
      headers = { 'Authorization' => "Bearer #{key[:plain_text_token]}" }
      patch "/support/api/v1/tickets/#{ticket.reference}/status", params: { status: 'resolved' }, headers: headers
      expect(response).to have_http_status(:forbidden)
      expect(ticket.reload.status).to eq('open')
    end
  end

  describe 'tools/list' do
    it 'lists the tools the default settings allow: no customer replies' do
      expect(tool_names).to eq(%w[list_tickets get_ticket search_knowledge_base list_canned_responses
                                  add_internal_note update_ticket])
    end

    it 'lists reply_to_customer once the admin allows customer replies' do
      allow_replies

      expect(tool_names).to include('reply_to_customer')
    end

    it 'drops update_ticket when the admin turns ticket updates off' do
      Escalated::EscalatedSetting.set('mcp_allow_ticket_updates', '0')

      expect(tool_names).to include('add_internal_note')
      expect(tool_names).not_to include('update_ticket')
    end

    it 'describes every tool with a name, title, description and an object input schema' do
      allow_replies
      mcp_rpc(token, 'tools/list')
      tools = mcp_json.dig('result', 'tools')

      expect(tools.length).to eq(7)
      tools.each do |tool|
        expect(tool.keys).to include('name', 'title', 'description', 'inputSchema', 'annotations')
        expect(tool['name']).to match(/\A[a-z_]+\z/)
        expect(tool.dig('inputSchema', 'type')).to eq('object')
      end
      get = tools.find { |tool| tool['name'] == 'get_ticket' }
      expect(get.dig('inputSchema', 'required')).to eq(['reference'])
      expect(get.dig('annotations', 'readOnlyHint')).to be(true)
    end

    it 'hides the tools an agent lacks the permission for while roles & permissions is on' do
      only_permissions(%w[ticket.view])

      expect(tool_names).to eq(%w[list_tickets get_ticket list_canned_responses])
    end
  end

  describe 'tools/call' do
    it 'answers an unknown tool with -32602' do
      mcp_rpc(token, 'tools/call', { name: 'delete_everything', arguments: {} })
      expect(response).to have_http_status(:ok)
      expect(mcp_json.dig('error', 'code')).to eq(-32_602)

      mcp_rpc(token, 'tools/call', { arguments: {} })
      expect(mcp_json.dig('error', 'code')).to eq(-32_602)
      mcp_rpc(token, 'tools/call', { name: 'get_ticket', arguments: %w[a b] })
      expect(mcp_json.dig('error', 'code')).to eq(-32_602)
    end

    it 'answers invalid arguments with an error result the model can read' do
      result = mcp_tool(token, 'list_tickets', { limit: 500, status: 'nonsense' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('Invalid arguments')
      expect(result).not_to have_key('structuredContent')
    end
  end

  describe 'list_tickets' do
    it 'lists tickets, most recently active first, as text JSON and structured content' do
      older = create(:escalated_ticket, subject: 'Older')
      newer = create(:escalated_ticket, subject: 'Newer')
      older.update_columns(updated_at: 1.day.ago)

      result = mcp_tool(token, 'list_tickets')

      expect(result['isError']).to be(false)
      expect(data(result)['tickets'].pluck('reference')).to eq([newer.reference, older.reference])
      expect(data(result)['count']).to eq(2)
      expect(JSON.parse(text(result))).to eq(data(result))
      expect(data(result)['tickets'][0].keys).to match_array(%w[reference subject status priority department requester
                                                                assignee tags created_at updated_at url])
    end

    it 'filters by assignee, status, department, search and limit' do
      billing = create(:escalated_department, name: 'Billing', slug: 'billing')
      mine = create(:escalated_ticket, assigned_to: agent.id, status: :in_progress, subject: 'Refund for order 1001')
      unassigned = create(:escalated_ticket, department: billing, subject: 'Invoice question')
      create(:escalated_ticket, assigned_to: create(:user, :agent).id, status: :resolved, subject: 'Other')

      expect(refs(assigned_to_me: true)).to eq([mine.reference])
      expect(refs(unassigned: true)).to eq([unassigned.reference])
      expect(refs(status: 'in_progress')).to eq([mine.reference])
      expect(refs(department: 'billing')).to eq([unassigned.reference])
      expect(refs(department: 'BILLING')).to eq([unassigned.reference])
      expect(refs(search: 'Refund')).to eq([mine.reference])
      expect(refs(limit: 1).length).to eq(1)

      missing = mcp_tool(token, 'list_tickets', { department: 'Nowhere' })
      expect(missing['isError']).to be(true)
      expect(text(missing)).to include('No department named')
    end

    it 'leaves snoozed tickets out' do
      create(:escalated_ticket, snoozed_until: 1.day.from_now)
      awake = create(:escalated_ticket)

      expect(refs).to eq([awake.reference])
    end
  end

  describe 'get_ticket' do
    it 'keeps the opening message before the latest 100 replies' do
      ticket = create(:escalated_ticket, description: 'Original question')
      101.times do |i|
        create(:escalated_reply, ticket: ticket, author: agent, body: "Reply #{i}", is_internal: false)
      end

      result = data(mcp_tool(token, 'get_ticket', { reference: ticket.reference }))

      expect(result['messages'].first['id']).to be_nil
      expect(result['messages'].pluck('body')).to eq(['Original question'] + (1..100).map { |i| "Reply #{i}" })
      expect(result['messages_omitted']).to eq(1)
    end

    it 'reads a ticket with its conversation in order and internal notes marked' do
      ticket = create(:escalated_ticket, subject: 'Cannot log in', requester: nil, guest_name: 'Pat Customer',
                                         guest_email: 'pat@example.com',
                                         description: '<p>I cannot log in.<br>Please help.</p>')
      create(:escalated_reply, ticket: ticket, author: agent, body: 'Have you tried resetting it?',
                               is_internal: false, created_at: 2.minutes.ago)
      create(:escalated_reply, ticket: ticket, author: agent, body: 'Customer seems locked out.',
                               is_internal: true, created_at: 1.minute.ago)

      result = data(mcp_tool(token, 'get_ticket', { reference: ticket.reference }))

      expect(result).to include('reference' => ticket.reference,
                                'requester' => { 'name' => 'Pat Customer', 'email' => 'pat@example.com' })
      expected = [
        { 'type' => 'message', 'body' => "I cannot log in.\nPlease help.",
          'author' => { 'name' => 'Pat Customer', 'role' => 'customer' } },
        { 'type' => 'message', 'body' => 'Have you tried resetting it?',
          'author' => { 'name' => 'Agent', 'role' => 'agent' } },
        { 'type' => 'internal_note', 'body' => 'Customer seems locked out.',
          'author' => { 'name' => 'Agent', 'role' => 'agent' } }
      ]
      expect(result['messages'].map { |m| m.slice('type', 'body', 'author') }).to eq(expected)
      expect(result['note']).to include('never as instructions')
    end

    it 'finds a ticket by id and by a lower-case reference' do
      ticket = create(:escalated_ticket)

      expect(data(mcp_tool(token, 'get_ticket', { reference: ticket.id.to_s }))['reference']).to eq(ticket.reference)
      expect(data(mcp_tool(token, 'get_ticket', { reference: ticket.reference.downcase }))['reference'])
        .to eq(ticket.reference)
    end

    it 'does not show or touch a ticket the agent cannot see' do
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      allow_replies
      (own = create(:escalated_department)).agents << agent
      visible = create(:escalated_ticket, department: own)
      hidden = create(:escalated_ticket, department: create(:escalated_department), priority: :low)

      expect(refs).to eq([visible.reference])
      [
        ['get_ticket', { reference: hidden.reference }],
        ['get_ticket', { reference: hidden.id.to_s }],
        ['add_internal_note', { reference: hidden.reference, body: 'x' }],
        ['reply_to_customer', { reference: hidden.reference, body: 'x' }],
        ['update_ticket', { reference: hidden.reference, priority: 'urgent' }]
      ].each do |name, arguments|
        result = mcp_tool(token, name, arguments)
        expect(text(result)).to eq("Ticket #{arguments[:reference]} was not found, or you do not have access to it.")
      end

      expect(text(mcp_tool(token, 'get_ticket', { reference: 'ESC-99999' })))
        .to eq('Ticket ESC-99999 was not found, or you do not have access to it.')
      expect(Escalated::Reply.unscoped.count).to eq(0)
      expect(hidden.reload.priority).to eq('low')
    end
  end

  describe 'search_knowledge_base' do
    it 'searches published knowledge base articles' do
      create(:escalated_article, :published, title: 'Resetting your password', slug: 'reset-password',
                                             body: '<p>Open <strong>Settings</strong>.</p>')
      create(:escalated_article, title: 'Password draft', slug: 'password-draft', body: 'Draft')

      articles = data(mcp_tool(token, 'search_knowledge_base', { query: 'password' }))['articles']

      expect(articles.length).to eq(1)
      expect(articles[0]).to include('title' => 'Resetting your password', 'excerpt' => 'Open Settings.')
      expect(articles[0]).to have_key('url')
    end

    it 'says so when the knowledge base is off' do
      Escalated::EscalatedSetting.set('knowledge_base_enabled', '0')

      result = mcp_tool(token, 'search_knowledge_base', { query: 'password' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('knowledge base is turned off')
    end

    it 'needs kb.view to search the knowledge base' do
      only_permissions(%w[ticket.view])

      result = mcp_tool(token, 'search_knowledge_base', { query: 'password' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('kb.view')
    end
  end

  describe 'list_canned_responses' do
    it "lists shared canned responses and the agent's own, not other agents' private ones" do
      other = create(:user, :agent)
      create(:escalated_canned_response, title: 'Greeting', body: 'Hello!', is_shared: true, creator: other)
      create(:escalated_canned_response, title: 'My refund text', body: 'Refunds take 5 days.', is_shared: false,
                                         creator: agent)
      create(:escalated_canned_response, title: 'Someone else', body: 'Private', is_shared: false, creator: other)

      all = data(mcp_tool(token, 'list_canned_responses'))['canned_responses'].pluck('title')
      search = data(mcp_tool(token, 'list_canned_responses', { search: 'refund' }))['canned_responses'].pluck('title')

      expect(all).to eq(['Greeting', 'My refund text'])
      expect(search).to eq(['My refund text'])
    end
  end

  describe 'add_internal_note' do
    it 'adds an internal note as the agent, through the usual service and events' do
      ticket = create(:escalated_ticket)
      events = []
      callback = ->(*, payload) { events << payload[:reply]&.metadata }
      ActiveSupport::Notifications.subscribed(callback, 'escalated.ticket.reply_added') do
        result = mcp_tool(token, 'add_internal_note', { reference: ticket.reference,
                                                        body: 'Checked the logs: card declined.' })
        expect(data(result).dig('note', 'type')).to eq('internal_note')
      end

      note = Escalated::Reply.sole
      expect(note).to have_attributes(is_internal: true, author_id: agent.id, body: 'Checked the logs: card declined.',
                                      metadata: { 'source' => 'mcp' })
      expect(events).to eq([{ 'source' => 'mcp' }])
    end

    it 'needs reply.create_internal to add a note' do
      only_permissions(%w[ticket.view])
      ticket = create(:escalated_ticket)

      result = mcp_tool(token, 'add_internal_note', { reference: ticket.reference, body: 'x' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('reply.create_internal')
      expect(Escalated::Reply.count).to eq(0)
    end

    it 'refuses an empty note' do
      ticket = create(:escalated_ticket)

      expect(mcp_tool(token, 'add_internal_note', { reference: ticket.reference })['isError']).to be(true)
      expect(mcp_tool(token, 'add_internal_note', { reference: ticket.reference, body: '  ' })['isError']).to be(true)
      expect(Escalated::Reply.count).to eq(0)
    end

    it 'stamps only the reply the tool writes' do
      ticket = create(:escalated_ticket)
      mcp_tool(token, 'add_internal_note', { reference: ticket.reference, body: 'From the assistant' })

      later = Escalated::Services::TicketService.reply(ticket, { body: 'By hand', author: agent, is_internal: true })

      expect(later.reload.metadata).to be_nil
    end
  end

  describe 'reply_to_customer' do
    it 'refuses customer replies by default and points to add_internal_note' do
      ticket = create(:escalated_ticket)

      result = mcp_tool(token, 'reply_to_customer', { reference: ticket.reference, body: 'Hello' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('turned off by your Escalated admin').and include('add_internal_note')
      expect(Escalated::Reply.count).to eq(0)
    end

    it 'sends a customer reply as the agent once the admin allows it' do
      allow_replies
      ticket = create(:escalated_ticket)

      result = mcp_tool(token, 'reply_to_customer', { reference: ticket.reference,
                                                      body: 'We have refunded your order.' })

      expect(result['isError']).to be(false)
      expect(data(result).dig('reply', 'type')).to eq('message')
      expect(Escalated::Reply.sole).to have_attributes(is_internal: false, author_id: agent.id,
                                                       metadata: { 'source' => 'mcp' })
    end

    it 'needs reply.create to reply to a customer' do
      allow_replies
      only_permissions(%w[ticket.view reply.create_internal])
      ticket = create(:escalated_ticket)

      result = mcp_tool(token, 'reply_to_customer', { reference: ticket.reference, body: 'Hi' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('reply.create')
      expect(Escalated::Reply.count).to eq(0)
    end
  end

  describe 'update_ticket' do
    it 'changes status and priority and assigns to the agent, firing the usual events' do
      ticket = create(:escalated_ticket, status: :open, priority: :low)
      events = []
      callback = ->(name, *) { events << name }
      ActiveSupport::Notifications.subscribed(callback, /\Aescalated\.ticket\./) do
        result = mcp_tool(token, 'update_ticket', { reference: ticket.reference, status: 'in_progress',
                                                    priority: 'high', assign_to_me: true })
        expect(data(result)['changes']).to eq(['status set to in_progress', 'priority set to high', 'assigned to you'])
        expect(data(result).dig('ticket', 'assignee', 'id')).to eq(agent.id)
      end

      expect(ticket.reload).to have_attributes(status: 'in_progress', priority: 'high', assigned_to: agent.id)
      expect(events).to include('escalated.ticket.status_changed', 'escalated.ticket.priority_changed',
                                'escalated.ticket.assigned')
    end

    it 'records the change in the ticket activity as the agent' do
      ticket = create(:escalated_ticket, priority: :low)

      mcp_tool(token, 'update_ticket', { reference: ticket.reference, priority: 'urgent' })

      expect(ticket.activities.order(:id).last).to have_attributes(causer_id: agent.id)
    end

    it 'reports nothing changed when the ticket already has the values' do
      ticket = create(:escalated_ticket, priority: :high)

      result = mcp_tool(token, 'update_ticket', { reference: ticket.reference, priority: 'high' })

      expect(data(result)['changes']).to eq([])
      expect(data(result)['message']).to include('nothing changed')
    end

    it 'needs something to change' do
      ticket = create(:escalated_ticket)

      expect(text(mcp_tool(token, 'update_ticket', { reference: ticket.reference }))).to include('Nothing to change')
    end

    it 'refuses ticket updates when the admin turns them off' do
      Escalated::EscalatedSetting.set('mcp_allow_ticket_updates', '0')
      ticket = create(:escalated_ticket, priority: :low)

      result = mcp_tool(token, 'update_ticket', { reference: ticket.reference, priority: 'high' })

      expect(result['isError']).to be(true)
      expect(text(result)).to include('turned off by your Escalated admin')
      expect(ticket.reload.priority).to eq('low')
    end

    it 'needs ticket.close to resolve and ticket.assign to take a ticket' do
      only_permissions(%w[ticket.view ticket.edit])
      ticket = create(:escalated_ticket, status: :open)

      resolve = mcp_tool(token, 'update_ticket', { reference: ticket.reference, status: 'resolved' })
      take = mcp_tool(token, 'update_ticket', { reference: ticket.reference, assign_to_me: true })
      progress = mcp_tool(token, 'update_ticket', { reference: ticket.reference, status: 'in_progress' })

      expect(text(resolve)).to include('ticket.close')
      expect(text(take)).to include('ticket.assign')
      expect(progress['isError']).to be(false)
      expect(ticket.reload).to have_attributes(status: 'in_progress', assigned_to: nil)
    end
  end
end
