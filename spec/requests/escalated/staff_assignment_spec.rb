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

  describe 'stored rules' do
    let(:agent) { create(:user, :agent) }
    let!(:ticket) { create(:escalated_ticket, status: :open, priority: :low, assigned_to: nil) }

    # Assigns the ticket and raises its priority through a rule of the given kind.
    def assign_by(kind, user_id, **more)
      case kind
      when :escalation
        rule = create(:escalated_escalation_rule, conditions: { 'status' => ['open'] }, actions: {
          'change_priority' => 'urgent', 'assign_to_agent_id' => user_id
        }.merge(more.stringify_keys))
        Escalated::Services::EscalationService.execute_actions(ticket, rule)
      when :automation
        Escalated::Automation.create!(name: 'A', active: true, position: 0,
                                      conditions: [{ 'field' => 'status', 'value' => 'open' }],
                                      actions: [{ 'type' => 'assign', 'value' => user_id },
                                                { 'type' => 'change_priority', 'value' => 'urgent' }])
        Escalated::Services::AutomationRunner.new.run
      when :workflow
        workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                               actions: [{ 'type' => 'assign_agent', 'value' => user_id },
                                                         { 'type' => 'change_priority', 'value' => 'urgent' }])
        Escalated::WorkflowEngine.new.process_event(workflow.trigger_event, ticket)
      end
      ticket.reload
    end

    %i[workflow automation escalation].each do |kind|
      it "assigns only staff through a #{kind} rule" do
        assign_by(kind, customer.id)
        expect(ticket).to have_attributes(assigned_to: nil, priority: 'urgent')
      end

      it "assigns an agent through a #{kind} rule" do
        expect(assign_by(kind, agent.id).assigned_to).to eq(agent.id)
      end
    end

    %i[workflow automation].each do |kind|
      it "still unassigns through a #{kind} rule without a value" do
        ticket.update!(assigned_to: agent.id)
        expect(assign_by(kind, nil).assigned_to).to be_nil
      end
    end

    it 'checks the assignee against the ticket as it is now' do
      here, there = create_list(:escalated_department, 2)
      here.agents << agent
      ticket.update!(department: here)
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      # Moved by somebody else after the rule loaded it.
      Escalated::Ticket.where(id: ticket.id).update_all(department_id: there.id)

      assign_by(:workflow, agent.id)

      expect(ticket).to have_attributes(department_id: there.id, assigned_to: nil)
    end

    it 'checks the assignee of a workflow in the department a later action moves the ticket to' do
      here, there = create_list(:escalated_department, 2)
      newcomer = create(:user, :agent)
      here.agents << agent
      there.agents << newcomer
      allow(Escalated.configuration).to receive(:visibility).and_return('department')

      { agent => nil, newcomer => newcomer.id }.each do |user, assigned|
        ticket.update!(department: here, assigned_to: nil)
        workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                               actions: [{ 'type' => 'assign_agent', 'value' => user.id },
                                                         { 'type' => 'set_department', 'value' => there.id }])
        Escalated::WorkflowEngine.new.process_event(workflow.trigger_event, ticket)
        workflow.destroy!

        expect(ticket.reload).to have_attributes(department_id: there.id, assigned_to: assigned)
      end
    end

    it 'checks the assignee of a workflow where the ticket is when the assignment runs' do
      there, elsewhere = create_list(:escalated_department, 2)
      there.agents << agent
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                             actions: [{ 'type' => 'set_department', 'value' => there.id },
                                                       { 'type' => 'send_webhook', 'value' => 'https://example.test' },
                                                       { 'type' => 'assign_agent', 'value' => agent.id }])
      engine = Escalated::WorkflowEngine.new
      # Somebody moves the ticket while the webhook is being sent.
      allow(engine).to receive(:send_webhook) do
        Escalated::Ticket.where(id: ticket.id).update_all(department_id: elsewhere.id)
      end

      engine.process_event(workflow.trigger_event, ticket)

      expect(ticket.reload).to have_attributes(department_id: elsewhere.id, assigned_to: nil)
    end

    it 'assigns a ticket created with a subject that sets its account' do
      company = create(:user)
      allow(Escalated.configuration).to receive(:accounts).and_return(enabled: true, resolver: ->(_model) { company })
      create(:escalated_workflow, trigger_event: 'ticket.created', conditions: { 'all' => [] },
                                  actions: [{ 'type' => 'assign_agent', 'value' => agent.id }])

      created = Escalated::Services::TicketService.create(subject: 'Help', description: 'x', subjects: [customer])

      expect(created).not_to be_changed
      expect(created.reload).to have_attributes(assigned_to: agent.id, account_id: company.id.to_s)
    end

    it 'assigns a ticket that has unsaved changes and keeps them' do
      ticket.subject = 'Edited'
      Escalated::TicketAccess.assign_stored!(ticket, agent.id)
      expect(ticket.reload).to have_attributes(subject: 'Edited', assigned_to: agent.id)
    end

    # Runs a workflow that assigns the ticket and moves it to a department that
    # is deleted while the webhook between them is being sent.
    def assign_and_lose_the_department(user, department, delayed:)
      actions = [{ 'type' => 'assign_agent', 'value' => user.id },
                 { 'type' => 'send_webhook', 'value' => 'https://example.test' },
                 { 'type' => 'set_department', 'value' => department.id },
                 { 'type' => 'change_priority', 'value' => 'urgent' }]
      actions = [{ 'type' => 'delay', 'value' => 0, 'remaining_actions' => actions }] if delayed
      workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                             actions: actions)
      engine = Escalated::WorkflowEngine.new
      allow(engine).to receive(:send_webhook) { department.destroy! }
      engine.process_event(workflow.trigger_event, ticket)
      engine.process_delayed_actions
      Escalated::WorkflowLog.last.actions_executed.pluck('result').tap { workflow.destroy! }
    end

    { 'an assignment' => false, 'a delayed assignment' => true }.each do |name, delayed|
      it "takes back #{name} when the move it was checked against fails" do
        allow(Escalated.configuration).to receive(:visibility).and_return('department')
        here = create(:escalated_department)
        both = create(:user, :agent)
        here.agents << both

        { agent => nil, both => both.id }.each do |user, assigned|
          ticket.update!(department: here, assigned_to: nil, priority: :low)
          there = create(:escalated_department).tap { |department| department.agents << user }
          results = assign_and_lose_the_department(user, there, delayed: delayed)

          expect(ticket.reload).to have_attributes(department_id: here.id, assigned_to: assigned, priority: 'urgent')
          expect(results).to eq([assigned ? 'executed' : 'failed', 'executed', 'failed', 'executed']) unless delayed
        end
      end
    end

    it 'keeps the unsaved changes of the caller when a workflow action fails' do
      workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                             actions: [{ 'type' => 'set_department', 'value' => 987_654 },
                                                       { 'type' => 'change_priority', 'value' => 'urgent' }])
      ticket.subject = 'Edited'

      Escalated::WorkflowEngine.new.process_event(workflow.trigger_event, ticket)

      expect(ticket.reload).to have_attributes(subject: 'Edited', priority: 'urgent', department_id: nil)
    end

    it 'checks an assignment only against a move that comes before the next one' do
      here, there = create_list(:escalated_department, 2)
      here.agents << agent
      ticket.update!(department: here)
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                             actions: [{ 'type' => 'assign_agent', 'value' => agent.id },
                                                       { 'type' => 'assign_agent', 'value' => nil },
                                                       { 'type' => 'set_department', 'value' => there.id }])
      engine = Escalated::WorkflowEngine.new

      expect(engine.dry_run(workflow, ticket)[:actions].pluck(:would_execute)).to all(be(true))
      engine.process_event(workflow.trigger_event, ticket)

      expect(Escalated::WorkflowLog.last.actions_executed.pluck('result')).to all(eq('executed'))
      expect(ticket.reload).to have_attributes(department_id: there.id, assigned_to: nil)
    end

    it 'looks ahead over delayed actions queued at slightly different times' do
      there = create(:escalated_department)
      there.agents << agent
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      workflow = create(:escalated_workflow, actions: [{ 'type' => 'assign_agent', 'value' => agent.id },
                                                       { 'type' => 'set_department', 'value' => there.id }])
      workflow.actions.each_with_index do |action, index|
        Escalated::DelayedAction.create!(workflow: workflow, ticket: ticket, action_data: action,
                                         execute_at: 1.minute.ago + (index * 0.02))
      end

      Escalated::WorkflowEngine.new.process_delayed_actions

      expect(ticket.reload).to have_attributes(department_id: there.id, assigned_to: agent.id)
    end

    it 'checks a delayed assignment where a later delayed action moves the ticket' do
      here, there = create_list(:escalated_department, 2)
      newcomer = create(:user, :agent)
      here.agents << agent
      there.agents << newcomer
      allow(Escalated.configuration).to receive(:visibility).and_return('department')

      { agent => nil, newcomer => newcomer.id }.each do |user, assigned|
        ticket.update!(department: here, assigned_to: nil)
        remaining = [{ 'type' => 'assign_agent', 'value' => user.id },
                     { 'type' => 'set_department', 'value' => there.id }]
        workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                               actions: [{ 'type' => 'delay', 'value' => 0,
                                                           'remaining_actions' => remaining }])
        Escalated::WorkflowEngine.new.process_event(workflow.trigger_event, ticket)
        workflow.update!(trigger_event: 'ticket.closed')
        Escalated::WorkflowEngine.new.process_delayed_actions

        expect(ticket.reload).to have_attributes(department_id: there.id, assigned_to: assigned)
      end
    end

    it 'lists only the applied actions in the escalation activity' do
      there = create(:escalated_department)
      applied = [[customer.id, 987_654, 'vip'], [agent.id, there.id, ['vip']]].map do |user_id, department_id, tags|
        assign_by(:escalation, user_id, assign_to_department_id: department_id, add_tags: tags)
        ticket.activities.where(action: 'ticket_escalated').order(:id).last.details['actions_applied']
      end

      expect(applied).to eq([%w[change_priority],
                             %w[change_priority assign_to_agent_id assign_to_department_id add_tags]])
    end

    it 'previews the actions a workflow would refuse' do
      here, there = create_list(:escalated_department, 2)
      here.agents << agent
      ticket.update!(department: here)
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      assign = { 'type' => 'assign_agent', 'value' => agent.id }
      move = { 'type' => 'set_department', 'value' => there.id }
      gone = { 'type' => 'set_department', 'value' => 987_654 }

      previews = [[assign, gone], [assign, move], [move, assign]].map do |actions|
        workflow = create(:escalated_workflow, conditions: { 'all' => [] }, actions: actions)
        Escalated::WorkflowEngine.new.dry_run(workflow, ticket)[:actions].pluck(:would_execute)
      end

      expect(previews).to eq([[true, false], [false, true], [true, false]])
      expect(ticket.reload).to have_attributes(department_id: here.id, assigned_to: nil)
    end

    it 'runs the actions of a workflow in their stored order' do
      first, last = create_list(:escalated_department, 2)
      first.agents << agent
      allow(Escalated.configuration).to receive(:visibility).and_return('department')
      workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                             actions: [{ 'type' => 'assign_agent', 'value' => agent.id },
                                                       { 'type' => 'set_department', 'value' => 987_654 },
                                                       { 'type' => 'set_department', 'value' => first.id },
                                                       { 'type' => 'add_note', 'value' => 'In {{department}}' },
                                                       { 'type' => 'set_department', 'value' => last.id }])

      Escalated::WorkflowEngine.new.process_event(workflow.trigger_event, ticket)

      expect(ticket.reload).to have_attributes(department_id: last.id, assigned_to: agent.id)
      expect(ticket.replies.sole.body).to eq("In #{first.name}")
      expect(Escalated::WorkflowLog.last.actions_executed.pluck('type'))
        .to eq(%w[assign_agent set_department set_department add_note set_department])
    end

    it 'runs the other actions of a workflow whose department cannot be used' do
      [true, 987_654].each do |department_id|
        ticket.update!(assigned_to: nil, priority: :low)
        workflow = create(:escalated_workflow, trigger_event: 'ticket.updated', conditions: { 'all' => [] },
                                               actions: [{ 'type' => 'set_department', 'value' => department_id },
                                                         { 'type' => 'assign_agent', 'value' => agent.id },
                                                         { 'type' => 'change_priority', 'value' => 'urgent' }])

        Escalated::WorkflowEngine.new.process_event(workflow.trigger_event, ticket)
        workflow.destroy!

        expect(ticket).not_to be_changed
        expect(ticket.reload).to have_attributes(department_id: nil, assigned_to: agent.id, priority: 'urgent')
      end
    end

    it 'checks the assignee of an escalation rule in the department it moves the ticket to' do
      here, there = create_list(:escalated_department, 2)
      here.agents << agent
      ticket.update!(department: here)
      allow(Escalated.configuration).to receive(:visibility).and_return('department')

      assign_by(:escalation, agent.id, assign_to_department_id: there.id)

      expect(ticket).to have_attributes(department_id: there.id, assigned_to: nil)
    end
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
