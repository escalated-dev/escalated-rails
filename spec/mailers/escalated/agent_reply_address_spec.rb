# frozen_string_literal: true

require 'rails_helper'

# Which Reply-To each recipient's copy of a ticket notification carries, and
# what agent reply by email adds to the body.
RSpec.describe Escalated::TicketMailer do
  include ActiveJob::TestHelper

  let(:secret) { 'test-secret' }
  let(:domain) { 'support.example.com' }
  let(:agent_replies) { { enabled: false } }
  let(:customer) { create(:user, email: 'sam@customer.test') }
  let(:agent) { create(:user, :agent, email: 'dana@example.com') }
  let(:department) { create(:escalated_department, email: 'billing@example.com') }
  let(:ticket) do
    create(:escalated_ticket, requester: customer, assigned_to: agent.id, department: department,
                              description: 'The printer is on fire.')
  end
  let(:customer_reply) { create(:escalated_reply, ticket: ticket, author: customer, body: 'It is still smoking.') }
  let(:agent_reply) { create(:escalated_reply, ticket: ticket, author: agent, body: 'Replacement ships Monday.') }
  let(:rule) do
    create(:escalated_escalation_rule, actions: { 'notification_recipients' => ['lead@example.com'] })
  end

  before do
    allow(Escalated.configuration).to receive_messages(email_inbound_secret: secret, email_domain: domain)
    allow(Escalated.configuration).to receive(:agent_replies) { agent_replies }
  end

  def requester_address
    Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, domain)
  end

  def agent_address
    Escalated::Mail::MessageIdUtil.build_agent_reply_to(ticket.id, agent.id, secret, domain)
  end

  # Every notification, with the person it goes to.
  def every_notification
    {
      'new ticket (requester)' => [described_class.new_ticket(ticket), customer],
      'reply from the agent (requester)' => [described_class.reply_received(ticket, agent_reply), customer],
      'reply from the customer (assignee)' => [described_class.reply_received(ticket, customer_reply), agent],
      'assigned (assignee)' => [described_class.ticket_assigned(ticket), agent],
      'status changed (requester)' => [described_class.status_changed(ticket), customer],
      'resolved (requester)' => [described_class.ticket_resolved(ticket), customer],
      'SLA breach (assignee)' => [described_class.sla_breach(ticket, agent), agent],
      'escalated (assignee)' => [described_class.ticket_escalated(ticket, rule, agent), agent]
    }
  end

  def reply_to(mail)
    mail['Reply-To'].to_s
  end

  it "gives every recipient today's Reply-To while agent replies are off" do
    every_notification.each do |name, (mail, _recipient)|
      expect(reply_to(mail)).to eq(requester_address), name
    end
    expect(reply_to(described_class.sla_breach(ticket))).to eq(requester_address)
    expect(reply_to(described_class.ticket_escalated(ticket, rule))).to eq(requester_address)
  end

  it 'leaves the mail body as it was while the options are off' do
    expect(described_class.reply_received(ticket, customer_reply).text_part.body.decoded)
      .to eq("#{ticket.reference}\nIt is still smoking.\n\n")
    expect(described_class.ticket_assigned(ticket).text_part.body.decoded).to eq("#{ticket.reference}\n\n")
    expect(described_class.new_ticket(ticket).html_part.body.decoded)
      .to include("<body>\n    <p>#{ticket.reference}: #{ticket.subject}</p>\n\n  </body>")
  end

  it 'sends one SLA breach and one escalation message to everyone while agent replies are off' do
    expect(described_class.sla_breach(ticket).to).to eq(['dana@example.com', 'billing@example.com'])
    expect(described_class.ticket_escalated(ticket, rule).to)
      .to eq(['lead@example.com', 'dana@example.com', 'billing@example.com'])

    described_class.deliver_sla_breach(ticket)
    described_class.deliver_ticket_escalated(ticket, rule)

    expect(enqueued_jobs.size).to eq(2)
  end

  context 'with agent replies on' do
    let(:agent_replies) { { enabled: true } }

    it "binds each follower's copy to that follower" do
      follower = create(:user, :agent)
      expected = Escalated::Mail::MessageIdUtil.build_agent_reply_to(ticket.id, follower.id, secret, domain)
      copies = [described_class.reply_received(ticket, agent_reply, follower),
                described_class.ticket_assigned(ticket, follower), described_class.status_changed(ticket, follower)]

      copies.each do |copy|
        expect(copy.to).to eq([follower.email])
        expect(reply_to(copy)).to eq(expected)
      end
    end

    it 'gives a staff recipient their own Reply-To and everyone else the ticket one' do
      every_notification.each do |name, (mail, recipient)|
        expected = recipient == agent ? agent_address : requester_address
        expect(reply_to(mail)).to eq(expected), name
      end
    end

    it 'keeps the requester Reply-To for a staff member who is the requester' do
      own_ticket = create(:escalated_ticket, requester: agent)

      expect(reply_to(described_class.new_ticket(own_ticket)))
        .to eq(Escalated::Mail::MessageIdUtil.build_reply_to(own_ticket.id, secret, domain))
    end

    it 'keeps the requester Reply-To for an address that is not a staff user' do
      expect(reply_to(described_class.sla_breach(ticket, 'billing@example.com'))).to eq(requester_address)
      expect(reply_to(described_class.ticket_escalated(ticket, rule, 'lead@example.com'))).to eq(requester_address)
    end

    it 'splits the SLA breach and escalation mails per recipient' do
      described_class.deliver_sla_breach(ticket)
      described_class.deliver_ticket_escalated(ticket, rule)

      recipients = enqueued_jobs.map { |job| [job[:args][1], job[:args][3]['args'].last] }
      expect(recipients.map(&:first)).to eq(%w[sla_breach sla_breach ticket_escalated ticket_escalated
                                               ticket_escalated])
      expect(recipients.map(&:last)).to include('billing@example.com', 'lead@example.com')

      perform_enqueued_jobs
      mails = ActionMailer::Base.deliveries.last(5)
      expect(mails.map(&:to)).to all(have_attributes(size: 1))
      agent_copies = mails.select { |mail| mail.to == ['dana@example.com'] }
      expect(agent_copies.map { |mail| reply_to(mail) }).to eq([agent_address, agent_address])
      expect((mails - agent_copies).map { |mail| reply_to(mail) }).to all(eq(requester_address))
    end

    it "shows the marker, the hint and the customer's words in a staff copy" do
      reply = described_class.reply_received(ticket, customer_reply).text_part.body.decoded
      assigned = described_class.ticket_assigned(ticket).text_part.body.decoded
      customer_copy = described_class.reply_received(ticket, agent_reply).text_part.body.decoded

      expect(reply).to include('##- Reply above this line -##')
      expect(reply).to include('Reply to this email to answer the customer, or start with #note for an internal note.')
      expect(reply).to include('It is still smoking.')
      expect(assigned).to include('Reply to this email to answer the customer')
      expect(assigned).to include('The printer is on fire.')
      expect(customer_copy).to include('##- Reply above this line -##')
      expect(customer_copy).not_to include('#note')
    end
  end

  it 'sets no Reply-To without an inbound secret, even with agent replies on' do
    agent_replies[:enabled] = true
    allow(Escalated.configuration).to receive(:email_inbound_secret).and_return('')

    expect(described_class.ticket_assigned(ticket)['Reply-To']).to be_nil
    expect(described_class.ticket_assigned(ticket).text_part.body.decoded).not_to include('#note')
  end

  it 'adds the marker for requesters when only requester stripping is on' do
    Escalated::EscalatedSetting.set('strip_quoted_requester_replies', '1')

    expect(described_class.reply_received(ticket, agent_reply).text_part.body.decoded)
      .to include('##- Reply above this line -##')
  end

  describe '#agent_reply_rejected' do
    it 'tells the agent why, marked auto-generated and with no Reply-To' do
      mail = described_class.agent_reply_rejected('dana@example.com', 'ESC-00042', 'sender_mismatch',
                                                  'https://help.example.com/support/agent/tickets/42')

      expect(mail.to).to eq(['dana@example.com'])
      expect(mail.subject).to eq('Your reply to ESC-00042 did not post')
      expect(mail['Auto-Submitted'].to_s).to eq('auto-generated')
      expect(mail['Reply-To']).to be_nil
      expect(mail.text_part.body.decoded)
        .to include('Your emailed reply to ticket ESC-00042 did not post: it was sent from an address that does not ' \
                    'match your account.')
      expect(mail.html_part.body.decoded).to include('https://help.example.com/support/agent/tickets/42')
    end
  end
end
