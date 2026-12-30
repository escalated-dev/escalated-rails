# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::Services::InboundEmailService do
  let(:secret) { 'test-secret' }
  let(:domain) { 'support.example.com' }
  let(:inbound_secret) { nil }
  let(:requester) { create(:user, email: 'owner@example.com') }

  before do
    allow(Escalated.configuration).to receive_messages(
      inbound_email_enabled: true,
      notification_channels: [],
      webhook_url: nil,
      email_inbound_secret: inbound_secret,
      email_domain: domain
    )
  end

  def message(**attrs)
    Escalated::Mail::InboundMessage.new(
      from_email: 'owner@example.com',
      from_name: 'Owner',
      to_email: "support@#{domain}",
      subject: 'Question',
      body_text: 'Hello',
      message_id: "<#{SecureRandom.hex(8)}@mail.example.net>",
      **attrs
    )
  end

  def process(msg)
    described_class.process(msg, adapter_name: 'mailgun')
  end

  def signed_reply_to(ticket)
    Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, domain)
  end

  it 'saves the ticket and the inbound record in one transaction on its own connection' do
    open = 0
    allow(Escalated::ApplicationRecord).to receive(:transaction).and_wrap_original do |original, *args, **opts, &block|
      open += 1
      original.call(*args, **opts, &block)
    ensure
      open -= 1
    end
    open_at_write = nil
    allow(Escalated::Services::TicketService).to receive(:create).and_wrap_original do |original, *args, **opts|
      open_at_write = open
      original.call(*args, **opts)
    end

    requester
    expect(process(message)).to be_processed
    expect(open_at_write).to eq(1)
  end

  it 'leaves a message alone that another worker finished in the meantime' do
    other = create(:escalated_ticket)
    allow(described_class).to receive(:agent_reply_address) do
      Escalated::InboundEmail.update_all(status: 'processed', ticket_id: other.id)
      nil
    end

    expect(process(message)).to have_attributes(status: 'processed', ticket_id: other.id)
    expect(Escalated::Ticket.count).to eq(1)
  end

  it 'announces a ticket only once it is saved' do
    dispatched = []
    allow(Escalated::Services::NotificationService).to receive(:dispatch) { |event, _| dispatched << event }
    allow(described_class).to receive(:store_attachments).and_raise(ActiveRecord::Deadlocked)

    # First as a guest, then as a known user.
    2.times do |attempt|
      requester if attempt == 1
      expect { described_class.process(message, adapter_name: 'imap', retry_later: true) }
        .to raise_error(ActiveRecord::Deadlocked)
    end
    expect(dispatched).to be_empty

    allow(described_class).to receive(:store_attachments)
    process(message)
    expect(dispatched).to eq([:ticket_created])
  end

  it 'raises a database error while storing an attachment only for a caller that tries again' do
    allow(Escalated::Services::AttachmentService).to receive(:store_content).and_raise(ActiveRecord::LockWaitTimeout)
    file = { filename: 'a.txt', content_type: 'text/plain', data: 'text' }

    expect { described_class.process(message(attachments: [file]), adapter_name: 'imap', retry_later: true) }
      .to raise_error(ActiveRecord::LockWaitTimeout)
    expect(Escalated::Ticket.count).to eq(0)
    expect(process(message(attachments: [file]))).to be_processed
  end

  it 'announces a reply everywhere else when its mail cannot be queued' do
    ticket = create(:escalated_ticket, requester: requester)
    allow(Escalated.configuration).to receive(:notification_channels).and_return([:email])
    allow(Escalated::TicketMailer).to receive(:reply_received).and_raise('queue is down')
    allow(Escalated::Services::NotificationService).to receive(:dispatch)
    allow(Escalated::Broadcasting).to receive(:reply_created)

    expect(process(message(subject: "RE: [#{ticket.reference}] Question"))).to be_processed
    expect(Escalated::TicketMailer).to have_received(:reply_received)
    expect(Escalated::Services::NotificationService).to have_received(:dispatch).with(:reply_added, anything)
    expect(Escalated::Broadcasting).to have_received(:reply_created)
  end

  it 'announces a ticket whose attachment cannot be uploaded' do
    allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ECONNREFUSED)
    allow(Escalated::Services::NotificationService).to receive(:dispatch)

    expect(process(message(attachments: [{ filename: 'a.txt', content_type: 'text/plain', data: 'text' }])))
      .to be_processed
    expect(Escalated::Services::NotificationService).to have_received(:dispatch).with(:ticket_created, anything)
    expect(Escalated::Ticket.sole.attachments).to be_empty
  end

  it 'shows workflows, webhooks and plugins the ticket as it was when the reply came' do
    Escalated::Services::WorkflowSubscriber.subscribe!
    ticket = create(:escalated_ticket, requester: requester, status: :resolved)
    resolved = { 'all' => [{ 'field' => 'status', 'value' => 'resolved' }] }
    [%w[change_priority urgent], %w[set_type incident]].each do |type, value|
      create(:escalated_workflow, trigger_event: 'reply.created', conditions: resolved,
                                  actions: [{ 'type' => type, 'value' => value }])
    end
    create(:escalated_workflow, trigger_event: 'reply.created', actions: [{ 'type' => 'set_type', 'value' => 'task' }],
                                conditions: { 'all' => [{ 'field' => 'priority', 'value' => 'low' }] })
    seen = []
    allow(Escalated::Services::WebhookDispatcher).to receive(:events_for) { |event, _| [event.to_s] }
    allow(Escalated::Services::WebhookDispatcher).to receive(:new)
      .and_return(instance_double(Escalated::Services::WebhookDispatcher).tap do |dispatcher|
        allow(dispatcher).to receive(:dispatch_later) { |name, data| seen << [name, data.dig('ticket', 'status')] }
      end)

    process(message(subject: "RE: [#{ticket.reference}] Question"))

    expect(seen).to include(%w[reply_added resolved], %w[status_changed reopened])
    expect(ticket.reload).to have_attributes(status: 'reopened', priority: 'urgent', ticket_type: 'incident')
  end

  it 'broadcasts each status change with the ticket as it was then' do
    ticket = create(:escalated_ticket, requester: requester)
    seen = []
    allow(Escalated::Broadcasting).to receive(:enabled?).and_return(true)
    allow(ActionCable.server).to receive(:broadcast) do |channel, payload|
      seen << payload[:data].values_at(:status, :new_status) if channel == 'escalated_agents'
    end

    Escalated::ApplicationRecord.transaction do
      Escalated::Services::TicketService.resolve(ticket, actor: nil)
      Escalated::Services::TicketService.close(ticket, actor: nil)
    end

    expect(seen).to eq([%w[resolved resolved], %w[closed closed]])
  end

  describe 'a redelivered message' do
    it 'returns the existing record instead of raising, and opens one ticket' do
      msg = message(message_id: '<redelivered@mail.example.net>')
      first = process(msg)

      expect { process(msg) }.not_to raise_error
      expect(process(msg).id).to eq(first.id)
      expect(Escalated::InboundEmail.where(message_id: '<redelivered@mail.example.net>').count).to eq(1)
      expect(Escalated::Ticket.count).to eq(1)
    end
  end

  describe 'without an inbound secret' do
    it 'accepts a reply from the requester matched by subject reference' do
      ticket = create(:escalated_ticket, requester: requester)

      inbound = process(message(from_email: 'Owner@Example.com', subject: "RE: [#{ticket.reference}] Question"))

      expect(inbound.ticket_id).to eq(ticket.id)
      expect(inbound.reply.author).to eq(requester)
    end

    it 'threads a guest reply through the canonical In-Reply-To Message-ID' do
      ticket = create(:escalated_ticket, requester: nil, guest_email: 'guest@example.com',
                                         guest_token: SecureRandom.hex(16))

      inbound = process(message(from_email: 'guest@example.com',
                                in_reply_to: "<ticket-#{ticket.id}@#{domain}>"))

      expect(inbound.ticket_id).to eq(ticket.id)
      expect(inbound.reply).to be_present
      expect(inbound.reply.author).to be_nil
    end

    it 'reopens a closed guest ticket when the guest replies' do
      ticket = create(:escalated_ticket, :closed, requester: nil, guest_email: 'guest@example.com',
                                                  guest_token: SecureRandom.hex(16))

      inbound = process(message(from_email: 'GUEST@example.com', subject: "RE: [#{ticket.reference}] Closed"))

      expect(inbound.ticket_id).to eq(ticket.id)
      expect(ticket.reload).to be_reopened
    end

    it 'opens a new ticket when a stranger quotes a ticket reference in the subject' do
      ticket = create(:escalated_ticket, requester: requester)

      inbound = process(message(from_email: 'stranger@example.net', subject: "RE: [#{ticket.reference}] Your order"))

      expect(inbound.status).to eq('processed')
      expect(inbound.ticket_id).not_to eq(ticket.id)
      expect(inbound.reply_id).to be_nil
      expect(ticket.replies.count).to eq(0)
      expect(Escalated::Ticket.find(inbound.ticket_id).guest_email).to eq('stranger@example.net')
    end

    it 'does not reopen a closed ticket for a stranger who threads onto it' do
      ticket = create(:escalated_ticket, :closed, requester: requester)

      inbound = process(message(from_email: 'stranger@example.net',
                                subject: "RE: [#{ticket.reference}] Closed",
                                in_reply_to: "<ticket-#{ticket.id}@#{domain}>"))

      expect(inbound.ticket_id).not_to eq(ticket.id)
      expect(ticket.reload).to be_closed
      expect(ticket.replies.count).to eq(0)
    end

    it 'reopens a closed ticket when the requester replies' do
      ticket = create(:escalated_ticket, :closed, requester: requester)

      inbound = process(message(subject: "RE: [#{ticket.reference}] Closed"))

      expect(inbound.ticket_id).to eq(ticket.id)
      expect(ticket.reload).to be_reopened
    end
  end

  describe 'with an inbound secret' do
    let(:inbound_secret) { secret }

    it 'never posts as an agent because the From header names one' do
      agent = create(:user, :agent, email: 'agent@example.com')
      ticket = create(:escalated_ticket, requester: requester)

      inbound = process(message(from_email: 'agent@example.com',
                                to_email: signed_reply_to(ticket),
                                subject: "RE: [#{ticket.reference}] Update",
                                in_reply_to: "<ticket-#{ticket.id}@#{domain}>"))

      expect(inbound.ticket_id).not_to eq(ticket.id)
      expect(ticket.replies.count).to eq(0)
      expect(Escalated::Reply.where(author: agent).count).to eq(0)
    end

    it 'requires the signed Reply-To address to link mail to a ticket' do
      ticket = create(:escalated_ticket, requester: requester)

      inbound = process(message(subject: "RE: [#{ticket.reference}] Question",
                                in_reply_to: "<ticket-#{ticket.id}@#{domain}>"))

      expect(inbound.ticket_id).not_to eq(ticket.id)
      expect(ticket.replies.count).to eq(0)
    end

    it 'rejects a forged Reply-To signature' do
      ticket = create(:escalated_ticket, requester: requester)

      inbound = process(message(to_email: "reply+#{ticket.id}.deadbeef@#{domain}"))

      expect(inbound.ticket_id).not_to eq(ticket.id)
      expect(ticket.replies.count).to eq(0)
    end

    it 'accepts a signed reply from the requester and reopens the ticket as the requester' do
      ticket = create(:escalated_ticket, :resolved, requester: requester)

      inbound = process(message(from_email: 'Owner@Example.com', to_email: signed_reply_to(ticket)))

      expect(inbound.ticket_id).to eq(ticket.id)
      expect(inbound.reply.author).to eq(requester)
      expect(ticket.reload).to be_reopened
    end
  end
end
