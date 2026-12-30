# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::Drivers::SyncedDriver do
  it 'tells the cloud about a change only once it is committed' do
    ticket = create(:escalated_ticket)
    allow(Escalated::Drivers::HostedApiClient).to receive(:emit)

    Escalated::ApplicationRecord.transaction do
      described_class.new.change_priority(ticket, 'high', actor: nil)
      raise ActiveRecord::Rollback
    end
    expect(Escalated::Drivers::HostedApiClient).not_to have_received(:emit)

    described_class.new.change_priority(ticket.reload, 'high', actor: nil)
    expect(Escalated::Drivers::HostedApiClient).to have_received(:emit).once
  end
end
