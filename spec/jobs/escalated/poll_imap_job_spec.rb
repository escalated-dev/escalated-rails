# frozen_string_literal: true

require 'rails_helper'
require 'net/imap'
require 'tmpdir'

# A message is marked read only once its outcome is recorded.
RSpec.describe Escalated::PollImapJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:imap) { instance_double(Net::IMAP) }
  let(:mailbox) { {} }
  let(:seen) { [] }
  let(:refusal) { Net::IMAP::NoResponseError.new(Struct.new(:data).new(Struct.new(:text).new('try later'))) }

  before do
    # Holds the lock and the position between the polls of one example.
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    allow(Escalated.configuration).to receive_messages(
      inbound_email_enabled: true, inbound_email_adapter: :imap, notification_channels: [], webhook_url: nil,
      email_inbound_secret: nil, email_domain: 'support.example.com',
      imap_host: 'imap.example.com', imap_port: 993, imap_encryption: :ssl,
      imap_username: 'support', imap_password: 'secret', imap_mailbox: 'INBOX'
    )
    allow(Net::IMAP).to receive(:new).and_return(imap)
    allow(imap).to receive_messages(login: nil, select: nil, logout: nil, disconnect: nil, responses: 17)
    allow(imap).to receive(:uid_search) { mailbox.keys - seen }
    allow(imap).to receive(:uid_fetch) do |uid, items|
      seen << uid unless items == ['BODY.PEEK[]']
      raw = mailbox.fetch(uid)
      raise raw if raw.is_a?(Exception)

      raw && [Struct.new(:attr).new({ 'BODY[]' => raw })]
    end
    allow(imap).to receive(:uid_store) { |uid, *| seen << uid }
  end

  def mail(number, from: 'Owner <owner@example.com>', id: "<m#{number}@mail.example.net>")
    headers = ["From: #{from}", 'To: support@support.example.com', "Subject: Question #{number}"]
    headers << "Message-ID: #{id}" if id
    "#{headers.join("\r\n")}\r\n\r\nHello #{number}\r\n"
  end

  it 'marks each message read after its ticket exists' do
    mailbox.merge!(7 => mail(7), 8 => mail(8))
    tickets_at_mark = []
    allow(imap).to receive(:uid_store) do |uid, *|
      tickets_at_mark << Escalated::Ticket.count
      seen << uid
    end

    expect(described_class.new.perform).to eq(total: 2, processed: 2, failed: 0)
    expect(tickets_at_mark).to eq([1, 2])
    expect(seen).to eq([7, 8])
  end

  it 'leaves the messages it did not get to unread when the run dies' do
    mailbox.merge!(7 => mail(7), 8 => mail(8))
    calls = 0
    allow(Escalated::Services::InboundEmailService).to receive(:process).and_wrap_original do |original, *args, **opts|
      raise Interrupt if (calls += 1) == 2

      original.call(*args, **opts)
    end

    expect { described_class.new.perform }.to raise_error(Interrupt)
    expect(seen).to eq([7])

    described_class.new.perform
    expect(seen).to eq([7, 8])
    expect(Escalated::Ticket.pluck(:subject)).to contain_exactly('Question 7', 'Question 8')
  end

  it 'leaves a message unread while nothing can be recorded' do
    mailbox[7] = mail(7)
    allow(Escalated::InboundEmail).to receive(:create!).and_raise(ActiveRecord::ConnectionNotEstablished)

    expect(described_class.new.perform).to include(processed: 0, failed: 1)
    expect(seen).to be_empty
  end

  [ActiveRecord::Deadlocked, ActiveRecord::ConnectionNotEstablished].each do |error|
    it "leaves a message unread and unrecorded after #{error}, and takes it on the next run" do
      mailbox[7] = mail(7)
      calls = 0
      allow(Escalated::Ticket).to receive(:create!).and_wrap_original do |original, *args|
        raise error, 'try again' if (calls += 1) == 1

        original.call(*args)
      end

      expect(described_class.new.perform).to include(processed: 0, failed: 1)
      expect(seen).to be_empty
      expect(Escalated::InboundEmail.count).to eq(0)

      expect(described_class.new.perform).to include(processed: 1)
      expect(seen).to eq([7])
    end
  end

  it 'records a message with a value the database will not take' do
    mailbox[7] = mail(7)
    allow(Escalated::Ticket).to receive(:create!).and_raise(ActiveRecord::ValueTooLong)

    described_class.new.perform
    expect(seen).to eq([7])
    expect(Escalated::InboundEmail.sole).to be_failed
  end

  it 'records a message that cannot be read, marks it read and goes on' do
    mailbox.merge!(6 => nil, 7 => "Subject: no sender\r\n\r\nx", 8 => mail(8))

    expect(described_class.new.perform).to eq(total: 3, processed: 1, failed: 2)
    expect(seen).to eq([6, 7, 8])
    failed = Escalated::InboundEmail.failed.order(:id)
    expect(failed.first.error_message).to start_with('IMAP UID 6, UIDVALIDITY 17: ')
    expect(failed.second.subject).to eq('no sender')
  end

  it 'goes on when the server will not mark a message read' do
    mailbox.merge!(7 => mail(7), 8 => mail(8))
    allow(imap).to receive(:uid_store) do |uid, *|
      raise refusal if uid == 7

      seen << uid
    end

    expect(described_class.new.perform).to include(processed: 2)
    expect(seen).to eq([8])
  end

  it 'gets past messages the server never marks read, with one record each' do
    mailbox.merge!(6 => nil, 7 => mail(7), 8 => mail(8))
    allow(imap).to receive(:uid_store).and_raise(refusal)

    results = Array.new(4) { described_class.new.perform(limit: 1) }

    expect(results.pluck(:processed, :failed)).to eq([[0, 1], [1, 0], [1, 0], [0, 0]])
    expect(Escalated::InboundEmail.order(:id).pluck(:status)).to eq(%w[failed processed processed])
    expect(Escalated::Ticket.count).to eq(2)
  end

  it 'leaves mail unread while its sender cannot be looked up' do
    user = create(:user, email: 'owner@example.com')
    mailbox[7] = mail(7)
    allow(User).to receive(:find_by).and_raise(ActiveRecord::ConnectionNotEstablished)
    described_class.new.perform
    expect(seen).to be_empty

    allow(User).to receive(:find_by).and_call_original
    described_class.new.perform
    expect(Escalated::Ticket.sole.requester).to eq(user)
  end

  it 'does not count refused downloads against the limit, up to a bound' do
    stub_const('Escalated::Mail::Adapters::ImapAdapter::REFUSED_LIMIT', 2)
    mailbox.merge!(5 => refusal, 7 => mail(7))
    described_class.new.perform(limit: 1)
    expect(seen).to eq([7])

    mailbox.merge!(6 => refusal, 8 => mail(8))
    described_class.new.perform(limit: 1)
    expect(seen).to eq([7])
  end

  it 'goes on after the messages a run stopped at, then turns to the oldest again' do
    stub_const('Escalated::Mail::Adapters::ImapAdapter::REFUSED_LIMIT', 2)
    mailbox.merge!(5 => refusal, 6 => refusal, 8 => mail(8))
    described_class.new.perform
    expect(seen).to be_empty

    mailbox[5] = mail(5)
    described_class.new.perform
    expect(seen).to eq([8, 5])
  end

  it 'gets past a message that ends the connection each time' do
    mailbox.merge!(7 => IOError.new('closed stream'), 8 => mail(8))

    2.times do
      described_class.new.perform
    rescue IOError
      next
    end

    expect(seen).to eq([8])
  end

  it 'returns to a message left unread while newer ones keep arriving' do
    mailbox.merge!(5 => refusal, 6 => mail(6), 7 => mail(7))
    described_class.new.perform(limit: 1)
    mailbox[5] = mail(5)

    (8..10).each do |uid|
      mailbox[uid] = mail(uid)
      described_class.new.perform(limit: 1)
    end

    expect(seen).to eq([6, 7, 5, 8])
  end

  it 'takes over an expired lock in the file store' do
    Dir.mktmpdir do |dir|
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::FileStore.new(dir))
      mailbox.merge!(7 => mail(7), 8 => mail(8))
      now = 0
      adapter = Escalated::Mail::Adapters::ImapAdapter.new
      allow(adapter).to receive(:monotonic_now) { now }
      # Takes too long, so its lock is left to run out.
      adapter.poll { now += Escalated::Mail::Adapters::ImapAdapter::HOLD_FOR.to_i }
      expect(described_class.new.perform).to include(total: 0)

      travel(16.minutes) { described_class.new.perform }
      expect(seen).to eq([7, 8])
    end
  end

  it 'stops when its lock is gone from the cache' do
    mailbox.merge!(7 => mail(7), 8 => mail(8))
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)

    Escalated::Mail::Adapters::ImapAdapter.new.poll { cache.clear || true }

    expect(seen).to eq([7])
  end

  it 'does not count a lost connection against the message' do
    mailbox[7] = IOError.new('closed stream')

    expect { described_class.new.perform }.to raise_error(IOError)
    expect(seen).to be_empty
    expect(Escalated::InboundEmail.count).to eq(0)
  end

  it 'tries a message the server would not hand over again on the next poll' do
    mailbox.merge!(7 => refusal, 8 => mail(8))

    described_class.new.perform
    expect(seen).to eq([8])
    expect(Escalated::InboundEmail.failed).to be_empty

    mailbox[7] = mail(7)
    described_class.new.perform
    expect(seen).to eq([8, 7])
  end

  it 'opens one ticket for a message without a Message-ID that is offered twice' do
    mailbox[7] = mail(7, id: nil)
    allow(imap).to receive(:uid_store).and_raise(IOError, 'closed stream')
    expect { described_class.new.perform }.to raise_error(IOError)

    allow(imap).to receive(:uid_store) { |uid, *| seen << uid }
    described_class.new.perform

    expect(seen).to eq([7])
    expect(Escalated::Ticket.count).to eq(1)
  end

  it 'stops taking messages when its hold on the mailbox runs out' do
    mailbox.merge!(7 => mail(7), 8 => mail(8))
    now = 0
    adapter = Escalated::Mail::Adapters::ImapAdapter.new
    allow(adapter).to receive(:monotonic_now) { now }
    taken = []

    adapter.poll do |message, _error, _id|
      taken << message.subject
      now += Escalated::Mail::Adapters::ImapAdapter::HOLD_FOR.to_i
    end

    expect(taken).to eq(['Question 7'])
    # Still held: its time has not run out for the others.
    expect(adapter.poll { taken << 'again' }).to eq(0)
  end

  it 'takes the delivery address when To names none' do
    mailbox[7] = mail(7).sub('To: support@support.example.com',
                             "Delivered-To: support@support.example.com\r\nTo: undisclosed-recipients:;")

    expect(described_class.new.perform).to include(processed: 1)
    expect(Escalated::InboundEmail.sole.to_email).to eq('support@support.example.com')
  end

  it 'keeps the case of a recipient before the @' do
    mailbox[7] = mail(7).sub('support@support.example.com', 'Support <reply+01HXYZ@Support.Example.com>')

    Escalated::Mail::Adapters::ImapAdapter.new.poll do |message, _error, _id|
      expect(message.to_email).to eq('reply+01HXYZ@support.example.com')
    end
  end

  it 'takes at most the limit, oldest first' do
    mailbox.merge!(9 => mail(9), 7 => mail(7), 8 => mail(8))

    described_class.new.perform(limit: 2)

    expect(seen).to eq([7, 8])
    expect(imap).to have_received(:uid_fetch).twice
  end

  it 'takes over a record left pending by a run that died, once it is old' do
    mailbox[7] = mail(7)
    record = Escalated::InboundEmail.create!(message_id: '<m7@mail.example.net>', from_email: 'owner@example.com',
                                             to_email: 'support@support.example.com', subject: 'Question 7',
                                             adapter: 'imap')

    described_class.new.perform
    expect(seen).to be_empty

    record.update_columns(updated_at: 11.minutes.ago)
    described_class.new.perform
    expect(record.reload).to be_processed
    expect(seen).to eq([7])
  end

  it 'leaves the mailbox alone while another run polls it' do
    mailbox[7] = mail(7, id: nil)
    nested = nil
    allow(imap).to receive(:login) { nested ||= described_class.new.perform }

    expect(described_class.new.perform).to include(processed: 1)
    expect(nested).to include(total: 0)
    expect(Escalated::Ticket.count).to eq(1)
  end

  it 'opens a guest ticket with no email address when From names several mailboxes' do
    Escalated::EscalatedSetting.set('guest_policy_mode', 'guest_user')
    Escalated::EscalatedSetting.set('guest_policy_user_id', create(:user).id.to_s)
    mailbox[7] = mail(7, from: 'a@example.com, <b@example.org>')

    described_class.new.perform

    ticket = Escalated::Ticket.sole
    expect([ticket.guest_email, ticket.requester,
            ticket.guest_name]).to eq([nil, nil, 'a@example.com, <b@example.org>'])
  end
end
