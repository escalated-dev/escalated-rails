# frozen_string_literal: true

require 'rails_helper'
require 'escalated/seeds/permissions'

RSpec.describe Escalated::Services::MacroService do
  let(:agent) { create(:user, :agent) }
  let(:ticket) { create(:escalated_ticket, status: :open, priority: :low) }

  before { allow(Escalated.configuration).to receive_messages(notification_channels: [], webhook_url: nil) }

  after { Escalated.configuration.access = {} }

  def macro(*actions)
    Escalated::Macro.create!(name: 'Macro', actions: actions.map { |type, value| { type: type, value: value } },
                             is_shared: true, created_by: agent.id)
  end

  def grant(*slugs)
    Escalated::Seeds::Permissions.seed!
    Escalated.configuration.access = { roles_permissions: true }
    role = Escalated::Role.create!(name: "Custom #{SecureRandom.hex(3)}")
    role.permissions = Escalated::Permission.where(slug: slugs)
    role.users << agent
  end

  it 'needs the permission of each action and changes nothing without it' do
    grant('ticket.view', 'ticket.edit', 'macro.view')

    closed = Escalated::Ticket.statuses[:closed]
    [%w[status resolved], ['status', closed], ['assign', agent.id], %w[reply Hi], %w[note Hi]].each do |action|
      expect { described_class.apply(macro(%w[priority high], action), ticket, actor: agent) }
        .to raise_error(Escalated::AccessControl::PermissionDenied), action.first
    end
    expect(ticket.reload).to have_attributes(priority: 'low', status: 'open', assigned_to: nil)
    expect(ticket.replies.count).to eq(0)

    described_class.apply(macro(%w[priority high]), ticket, actor: agent)
    expect(ticket.reload.priority).to eq('high')
  end

  it 'runs every action while roles are off' do
    described_class.apply(macro(['assign', agent.id], %w[note Hi]), ticket, actor: agent)

    expect(ticket.reload.assigned_to).to eq(agent.id)
    expect(ticket.replies.count).to eq(1)
  end

  it 'checks the assignee against the ticket as it is now' do
    allow(Escalated.configuration).to receive(:visibility).and_return('department')
    own, other = create_list(:escalated_department, 2)
    own.agents << agent
    ticket.update!(department_id: own.id)
    Escalated::Ticket.where(id: ticket.id).update_all(department_id: other.id)

    expect { described_class.apply(macro(%w[priority high], ['assign', agent.id]), ticket, actor: agent) }
      .to raise_error(Escalated::TicketAccess::InvalidAssignee)
    expect(ticket.reload.priority).to eq('low')
  end

  it 'changes nothing when the assignee is not staff' do
    expect { described_class.apply(macro(%w[priority high], ['assign', create(:user).id]), ticket, actor: agent) }
      .to raise_error(Escalated::TicketAccess::InvalidAssignee)
    expect(ticket.reload.priority).to eq('low')
  end
end
