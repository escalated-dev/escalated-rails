# frozen_string_literal: true

require 'rails_helper'

# Internal notes are never emailed to anyone (ADR 2026-12-10-agent-replies-by-email).
# A note raises :reply_added like a public reply, so the follower path must
# not turn it into a reply_received mail to the requester.
RSpec.describe Escalated::Services::TicketService, '.reply' do
  include ActiveJob::TestHelper

  let(:customer) { create(:user, email: 'sam@customer.test') }
  let(:agent) { create(:user, :agent, email: 'dana@example.com') }
  let(:follower) { create(:user, :agent, email: 'flo@example.com') }
  let(:ticket) { create(:escalated_ticket, requester: customer) }

  before do
    allow(Escalated.configuration).to receive_messages(notification_channels: [:email], webhook_url: nil)
    ticket.followers << follower
    ActionMailer::Base.deliveries.clear
  end

  it 'keeps live chat openings and replies out of requester and follower mail' do
    ticket.update!(channel: 'chat', status: :open)
    perform_enqueued_jobs do
      described_class.announce_created(ticket)
      described_class.reply(ticket, body: 'Hello', author: agent, is_internal: false)
      described_class.reply(ticket, body: 'Hi', author: customer, is_internal: false)
    end
    expect(ActionMailer::Base.deliveries).to be_empty

    ticket.update!(chat_ended_at: Time.current, status: :open)
    perform_enqueued_jobs do
      described_class.reply(ticket, body: 'Follow up', author: agent, is_internal: false)
    end
    expect(ActionMailer::Base.deliveries.flat_map(&:to)).to contain_exactly(customer.email, follower.email)
  end

  it 'emails nobody about an internal note on a followed ticket' do
    perform_enqueued_jobs do
      described_class.reply(ticket, body: 'Card ends 4242, refund it.', author: agent, is_internal: true)
    end

    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it 'never builds a reply mail for an internal note' do
    note = create(:escalated_reply, ticket: ticket, author: agent, is_internal: true, body: 'Internal only')

    expect(Escalated::TicketMailer.reply_received(ticket, note).message.to).to be_blank
  end

  it 'still emails the requester about a public reply' do
    perform_enqueued_jobs do
      described_class.reply(ticket, body: 'On it.', author: agent, is_internal: false)
    end

    expect(ActionMailer::Base.deliveries.flat_map(&:to)).to include('sam@customer.test')
  end
end
