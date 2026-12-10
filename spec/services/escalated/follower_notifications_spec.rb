# frozen_string_literal: true

require 'rails_helper'

# Follower emails go to the follower. Before, each follower triggered a copy
# of the requester's (or assignee's) email, so the requester got duplicates
# and an internal note was emailed to the customer once per follower.
RSpec.describe Escalated::Services::NotificationService, '.dispatch' do
  include ActiveJob::TestHelper

  let(:requester) { create(:user) }
  let(:assignee) { create(:user, :agent) }
  let(:author) { create(:user, :agent) }
  let(:followers) { create_list(:user, 2, :agent) }
  let(:ticket) { create(:escalated_ticket, requester: requester, assigned_to: assignee.id) }

  let(:deliveries) { ActionMailer::Base.deliveries }
  let(:recipients) { deliveries.flat_map { |mail| Array(mail.to) } }
  let(:staff_emails) { [assignee, author, *followers].map(&:email) }

  before do
    allow(Escalated.configuration).to receive_messages(notification_channels: [:email], webhook_url: nil)
    followers.each { |follower| ticket.followers << follower }
    ActionMailer::Base.deliveries.clear
  end

  after { ActionMailer::Base.deliveries.clear }

  def reply!(is_internal:, body: 'Refund approved on our side')
    perform_enqueued_jobs do
      Escalated::Services::TicketService.reply(ticket, body: body, author: author, is_internal: is_internal)
    end
  end

  describe 'an internal note' do
    it 'is never emailed to the requester' do
      reply!(is_internal: true)

      expect(recipients).not_to include(requester.email)
    end

    it 'emails nobody outside staff, and no follower' do
      reply!(is_internal: true)

      expect(recipients - staff_emails).to be_empty
      expect(recipients & followers.map(&:email)).to be_empty
    end

    it 'never puts the note in any email' do
      reply!(is_internal: true, body: 'Internal only: customer is on the fraud watchlist')

      expect(deliveries.map { |mail| mail.body.encoded }.join).not_to include('fraud watchlist')
    end
  end

  describe 'a public reply' do
    it 'emails each follower at their own address, once' do
      reply!(is_internal: false)

      followers.each do |follower|
        expect(recipients.count(follower.email)).to eq(1)
      end
    end

    it 'emails the requester once, not once per follower' do
      reply!(is_internal: false)

      expect(recipients.count(requester.email)).to eq(1)
    end

    it 'does not email the author when they follow the ticket' do
      ticket.followers << author
      reply!(is_internal: false)

      expect(recipients).not_to include(author.email)
    end
  end

  describe 'a status change' do
    it 'emails the requester once and each follower once' do
      perform_enqueued_jobs do
        Escalated::Services::TicketService.transition_status(ticket, :in_progress, actor: author)
      end

      expect(recipients.count(requester.email)).to eq(1)
      followers.each do |follower|
        expect(recipients.count(follower.email)).to eq(1)
      end
    end
  end

  describe 'an assignment' do
    it 'emails the assignee once and each follower once' do
      new_assignee = create(:user, :agent)

      perform_enqueued_jobs do
        Escalated::Services::TicketService.assign(ticket, new_assignee, actor: author)
      end

      expect(recipients.count(new_assignee.email)).to eq(1)
      expect(recipients).not_to include(requester.email)
      followers.each do |follower|
        expect(recipients.count(follower.email)).to eq(1)
      end
    end
  end
end
