# frozen_string_literal: true

require 'rails_helper'
require 'rake'

RSpec.describe 'escalated:newsletters:dispatch' do # rubocop:disable RSpec/DescribeClass
  before(:all) do # rubocop:disable RSpec/BeforeAfterAll
    Rails.application.load_tasks unless Rake::Task.task_defined?('escalated:newsletters:dispatch')
  end

  before do
    Rake::Task['escalated:newsletters:dispatch'].reenable
    ActionMailer::Base.deliveries.clear
  end

  it 'exits without sending when newsletters are disabled mid-flight' do
    allow(Escalated.configuration).to receive(:enable_newsletters?).and_return(false)
    newsletter = create(:escalated_newsletter, status: 'sending', summary_sent: 0)
    create_list(:escalated_newsletter_delivery, 5, newsletter: newsletter, status: 'pending')

    expect do
      Rake::Task['escalated:newsletters:dispatch'].invoke
    end.not_to raise_error

    expect(ActionMailer::Base.deliveries).to be_empty
    expect(newsletter.deliveries.pluck(:status)).to all(eq('pending'))
    expect(newsletter.reload.summary_sent).to eq(0)
  end

  it 'sends the others and fails at the end when one cannot be planned' do
    allow(Escalated.configuration).to receive(:enable_newsletters?).and_return(true)
    list = create(:escalated_newsletter_list)
    create(:escalated_newsletter_list_member, list: list, contact: create(:escalated_contact))
    broken, good = create_list(:escalated_newsletter, 2, target_list: list, status: 'scheduled',
                                                         scheduled_at: 1.minute.ago)
    allow(Escalated::NewsletterDelivery).to receive(:insert_all).and_wrap_original do |original, rows|
      original.call(rows)
      raise 'No space left' if rows.first[:newsletter_id] == broken.id
    end

    expect { Rake::Task['escalated:newsletters:dispatch'].invoke }
      .to raise_error(RuntimeError, /Could not plan newsletters: #{broken.id}\./)

    expect(broken.reload.status).to eq('scheduled')
    expect(broken.deliveries.count).to eq(0)
    expect(good.deliveries.pluck(:status)).to eq(['sent'])
  end
end
