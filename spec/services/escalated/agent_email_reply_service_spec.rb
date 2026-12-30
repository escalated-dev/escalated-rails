# frozen_string_literal: true

require 'rails_helper'

# Agent reply by email: a staff member answers a notification from their own
# mailbox and the reply posts on the ticket as them.
RSpec.describe Escalated::Services::AgentEmailReplyService do
  include ActiveJob::TestHelper

  let(:secret) { 'test-secret' }
  let(:domain) { 'support.example.com' }
  # The authserv-id dmarc_pass writes: our own receiving server.
  let(:agent_replies) { { enabled: true, trusted_authserv_ids: ['mx.support.example.com'] } }
  let(:customer) { create(:user, name: 'Sam Customer', email: 'sam@customer.test') }
  let(:agent) { create(:user, :agent, name: 'Dana Agent', email: 'dana@example.com') }
  let(:ticket) { create(:escalated_ticket, subject: 'Printer on fire', requester: customer) }

  before do
    allow(Escalated.configuration).to receive_messages(
      inbound_email_enabled: true,
      notification_channels: [:email],
      webhook_url: nil,
      email_inbound_secret: secret,
      email_domain: domain
    )
    allow(Escalated.configuration).to receive(:agent_replies) { agent_replies }
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
  end

  def fixture(name)
    File.read(File.expand_path("../../fixtures/email_replies/#{name}", __dir__), mode: 'rb').force_encoding('UTF-8')
  end

  def dmarc_pass(from_domain = 'example.com')
    Escalated::Mail::SenderAuthentication.from_authentication_results(
      "mx.support.example.com; dmarc=pass header.from=#{from_domain}"
    )
  end

  def agent_address(for_ticket = ticket, user = agent)
    Escalated::Mail::MessageIdUtil.build_agent_reply_to(for_ticket.id, user.id, secret, domain)
  end

  def agent_email(to, **overrides)
    Escalated::Mail::InboundMessage.new(
      from_email: 'dana@example.com',
      from_name: 'Dana Agent',
      to_email: to,
      subject: "RE: [#{ticket.reference}] Printer on fire",
      body_text: 'The replacement ships Monday.',
      message_id: "<#{SecureRandom.hex(8)}@example.com>",
      authentication: dmarc_pass,
      **overrides
    )
  end

  def process(message)
    Escalated::Services::InboundEmailService.process(message, adapter_name: 'postmark')
  end

  def rejection_notices(to: 'dana@example.com')
    enqueued_jobs.count do |job|
      args = job[:args]
      args[0] == 'Escalated::TicketMailer' && args[1] == 'agent_reply_rejected' && args[3]['args'][0] == to
    end
  end

  def customer_mails
    enqueued_jobs.count do |job|
      job[:args][0] == 'Escalated::TicketMailer' && job[:args][1] == 'reply_received'
    end
  end

  it 'posts an agent reply on the ticket and mails the customer once' do
    inbound = process(agent_email(agent_address))

    reply = Escalated::Reply.sole
    expect(inbound.status).to eq('processed')
    expect(inbound.ticket_id).to eq(ticket.id)
    expect(inbound.reply_id).to eq(reply.id)
    expect(reply.ticket_id).to eq(ticket.id)
    expect(reply.author).to eq(agent)
    expect(reply.is_internal).to be(false)
    expect(reply.body).to eq('The replacement ships Monday.')
    expect(Escalated::Ticket.count).to eq(1)
    expect(customer_mails).to eq(1)
    expect(rejection_notices).to eq(0)
  end

  it 'saves the reply and the inbound record in one transaction on its own connection' do
    open = 0
    allow(Escalated::ApplicationRecord).to receive(:transaction).and_wrap_original do |original, *args, **opts, &block|
      open += 1
      original.call(*args, **opts, &block)
    ensure
      open -= 1
    end
    open_at_write = nil
    allow(Escalated::Services::TicketService).to receive(:reply).and_wrap_original do |original, *args, **opts|
      open_at_write = open
      original.call(*args, **opts)
    end

    expect(process(agent_email(agent_address))).to be_processed
    expect(open_at_write).to eq(1)
  end

  it 'raises a failed lookup of the agent only for a caller that tries again' do
    mail = agent_email(agent_address)
    allow(User).to receive(:find_by).and_raise(ActiveRecord::ConnectionNotEstablished)

    expect { Escalated::Services::InboundEmailService.process(mail, adapter_name: 'imap', retry_later: true) }
      .to raise_error(ActiveRecord::ConnectionNotEstablished)
    expect(Escalated::InboundEmail.count).to eq(0)
    expect(process(mail).error_message).to eq('unknown_user')
  end

  it 'raises when a rejection cannot be saved' do
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::InboundEmail).to receive(:mark_rejected!).and_raise(ActiveRecord::Deadlocked)
    mail = agent_email(agent_address, from_email: 'other@example.com')

    expect { Escalated::Services::InboundEmailService.process(mail, adapter_name: 'imap', retry_later: true) }
      .to raise_error(ActiveRecord::Deadlocked)
  end

  it 'finds the agent address in Delivered-To when the adapter reports another recipient' do
    inbound = process(agent_email("support@#{domain}", headers: { 'Delivered-To' => agent_address }))

    expect(inbound.status).to eq('processed')
    expect(Escalated::Reply.count).to eq(1)
  end

  it "keeps today's behaviour for an agent writing to the requester address" do
    requester_address = Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, domain)

    inbound = process(agent_email(requester_address))

    expect(inbound.status).to eq('processed')
    expect(inbound.ticket_id).not_to eq(ticket.id)
    expect(Escalated::Ticket.count).to eq(2)
    expect(Escalated::Reply.where(ticket_id: ticket.id).count).to eq(0)
  end

  it 'rejects a reply from another From address and tells the agent at their stored address' do
    inbound = process(agent_email(agent_address, from_email: 'attacker@evil.test'))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_SENDER_MISMATCH)
    expect(Escalated::Ticket.count).to eq(1)
    expect(Escalated::Reply.count).to eq(0)
    expect(rejection_notices).to eq(1)
    expect(rejection_notices(to: 'attacker@evil.test')).to eq(0)
    expect(customer_mails).to eq(0)
  end

  it 'rejects a reply that fails DMARC while authentication is required' do
    failed = Escalated::Mail::SenderAuthentication.from_authentication_results(
      'mx.support.example.com; spf=fail smtp.mailfrom=example.com; dkim=none; dmarc=fail header.from=example.com'
    )

    inbound = process(agent_email(agent_address, authentication: failed))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_NOT_AUTHENTICATED)
    expect(Escalated::Reply.count).to eq(0)
    expect(Escalated::Ticket.count).to eq(1)
    expect(rejection_notices).to eq(1)
  end

  it 'rejects a reply with no authentication results while authentication is required' do
    inbound = process(agent_email(agent_address, authentication: nil))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq('not_authenticated')
  end

  it 'rejects header results while no trusted authserv-id is configured, and says setup is unfinished' do
    agent_replies[:trusted_authserv_ids] = []

    # A passing header, as the sender could have written it themselves.
    inbound = process(agent_email(agent_address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_AUTHENTICATION_NOT_CONFIGURED)
    expect(Escalated::Reply.count).to eq(0)
    expect(Escalated::Ticket.count).to eq(1)

    notice = Escalated::TicketMailer.agent_reply_rejected('dana@example.com', ticket.reference, inbound.error_message)
    expect(notice.text_part.body.to_s).to include('An administrator needs to finish the setup')
    expect(rejection_notices).to eq(1)
  end

  it 'accepts header results from a trusted authserv-id set on the admin settings page' do
    agent_replies[:trusted_authserv_ids] = []
    Escalated::EscalatedSetting.set('agent_replies_trusted_authserv_ids', 'mx.other.test, MX.Support.Example.com')

    inbound = process(agent_email(agent_address))

    expect(inbound.status).to eq('processed')
    expect(Escalated::Reply.count).to eq(1)
  end

  it 'rejects header results from an authserv-id that is not trusted' do
    forged = Escalated::Mail::SenderAuthentication.from_authentication_results(
      'mx.attacker.test; dmarc=pass header.from=example.com'
    )

    inbound = process(agent_email(agent_address, authentication: forged))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_NOT_AUTHENTICATED)
    expect(Escalated::Reply.count).to eq(0)
  end

  it 'accepts SES verdicts with no trusted authserv-id configured' do
    agent_replies[:trusted_authserv_ids] = []
    ses = Escalated::Mail::SenderAuthentication.from_ses_receipt(
      { 'spfVerdict' => { 'status' => 'PASS' }, 'dkimVerdict' => { 'status' => 'PASS' },
        'dmarcVerdict' => { 'status' => 'PASS' } },
      'dana@example.com'
    )

    inbound = process(agent_email(agent_address, authentication: ses))

    expect(inbound.status).to eq('processed')
    expect(Escalated::Reply.count).to eq(1)
  end

  it 'accepts an unauthenticated reply when authentication is not required' do
    agent_replies[:require_authentication] = false

    inbound = process(agent_email(agent_address, authentication: nil))

    expect(inbound.status).to eq('processed')
    expect(Escalated::Reply.count).to eq(1)
  end

  describe 'a tampered or re-pointed address' do
    let(:other) { create(:user, :agent, name: 'Other', email: 'other@example.com') }

    {
      'tampered MAC' => ->(address, _t, _a, _o) { address.sub(/\.\h{16}@/, '.0123456789abcdef@') },
      'another user id' => ->(address, _t, a, o) { address.sub(".a#{a.id}.", ".a#{o.id}.") },
      'another ticket id' => ->(address, t, _a, _o) { address.sub("reply+#{t.id}.", "reply+#{t.id + 1}.") }
    }.each do |name, tamper|
      it "is rejected without a notice (#{name})" do
        inbound = process(agent_email(tamper.call(agent_address, ticket, agent, other)))

        expect(inbound.status).to eq('rejected')
        expect(inbound.error_message).to eq(described_class::REJECT_INVALID_ADDRESS)
        expect(Escalated::Ticket.count).to eq(1)
        expect(Escalated::Reply.count).to eq(0)
        expect(rejection_notices).to eq(0)
        expect(rejection_notices(to: 'other@example.com')).to eq(0)
      end
    end
  end

  it 'rejects an address naming a user that no longer exists, without a notice' do
    address = agent_address
    agent.destroy!

    inbound = process(agent_email(address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_UNKNOWN_USER)
    expect(enqueued_jobs.count { |job| job[:args][1] == 'agent_reply_rejected' }).to eq(0)
  end

  it 'rejects a reply to a ticket that no longer exists and tells the agent' do
    address = agent_address
    ticket.destroy!

    inbound = process(agent_email(address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_TICKET_NOT_FOUND)
    expect(Escalated::Ticket.count).to eq(0)
    expect(rejection_notices).to eq(1)
  end

  it "rejects a reply from an agent who lost access to the ticket's department" do
    allow(Escalated.configuration).to receive(:visibility).and_return('department')
    department = create(:escalated_department)
    ticket.update!(department: department)

    inbound = process(agent_email(agent_address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_NO_ACCESS)
    expect(Escalated::Reply.count).to eq(0)
    expect(rejection_notices).to eq(1)

    # Back in the department, the same kind of reply posts.
    department.agents << agent
    expect(process(agent_email(agent_address)).status).to eq('processed')
  end

  it 'rejects a reply from someone who is no longer staff' do
    address = agent_address
    agent.update!(is_agent: false, role: 'customer')

    inbound = process(agent_email(address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq('no_access')
  end

  it 'rejects a reply from a domain that is not allowed' do
    agent_replies[:allowed_domains] = ['corp.example.net']

    inbound = process(agent_email(agent_address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq('domain_not_allowed')

    Escalated::EscalatedSetting.set('agent_replies_allowed_domains', 'example.com, corp.example.net')
    expect(process(agent_email(agent_address)).status).to eq('processed')
  end

  {
    'Gmail' => ['gmail.txt', "I've reset the printer queue. Can you try again and let me know?\n\nDana"],
    'Outlook' => ['outlook.txt', "Hi Sam,\n\nThe replacement ships Monday.\n\nRegards,\nDana Agent"],
    'Apple Mail' => ['apple-macos.txt', "Will do, I'll send the label today."]
  }.each do |client, (file, expected)|
    it "saves only the new text of an agent reply with quoted history (#{client})" do
      process(agent_email(agent_address, body_text: fixture(file)))

      expect(Escalated::Reply.sole.body).to eq(expected)
    end
  end

  it 'saves only the new markup of an HTML-only agent reply' do
    process(agent_email(agent_address, body_text: nil, body_html: fixture('outlook.html')))

    body = Escalated::Reply.sole.body
    expect(body).to include('<i>Monday</i>')
    expect(body).not_to include('From:')
    expect(body).not_to include('Reply above this line')
  end

  it 'rejects an agent reply with nothing above the quote' do
    inbound = process(agent_email(agent_address, body_text: "On Tue, Dec 9, 2026 at 10:15 AM Acme <x@y.test> wrote:\n" \
                                                            "> ##- Reply above this line -##\n> old"))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq('empty_body')
    expect(Escalated::Reply.count).to eq(0)
  end

  it 'saves a #note reply as an internal note and does not mail the customer' do
    process(agent_email(agent_address,
                        body_text: "\n#note\nCustomer is on the legacy plan, check billing first.\n\n" \
                                   "On Tue, Dec 9, 2026 at 10:15 AM Acme <x@y.test> wrote:\n> old"))

    reply = Escalated::Reply.sole
    expect(reply.is_internal).to be(true)
    expect(reply.body).to eq('Customer is on the legacy plan, check billing first.')
    expect(reply.author).to eq(agent)
    expect(customer_mails).to eq(0)
  end

  it 'reads #note from an HTML-only reply' do
    process(agent_email(agent_address, body_text: nil, body_html: '<div>#NOTE<br>Checked the logs.</div>'))

    reply = Escalated::Reply.sole
    expect(reply.is_internal).to be(true)
    expect(reply.body).to include('Checked the logs.')
    expect(reply.body).not_to include('#NOTE')
  end

  it 'treats #note only as an exact first line' do
    process(agent_email(agent_address, body_text: "See #note below\n#note"))

    expect(Escalated::Reply.sole.is_internal).to be(false)
  end

  it 'ignores an out-of-office reply from an agent without a notice' do
    inbound = process(agent_email(agent_address, headers: { 'Auto-Submitted' => 'auto-replied' },
                                                 body_text: 'I am out of the office until Monday.',
                                                 authentication: nil))

    expect(inbound.status).to eq('ignored')
    expect(Escalated::Reply.count).to eq(0)
    expect(Escalated::Ticket.count).to eq(1)
    expect(rejection_notices).to eq(0)
  end

  it 'rate-limits rejection notices per person' do
    5.times { |i| process(agent_email(agent_address, from_email: "spoof#{i}@evil.test")) }

    expect(Escalated::InboundEmail.rejected.count).to eq(5)
    expect(rejection_notices).to eq(3)
  end

  it 'sends no rejection notice when notices are turned off' do
    Escalated::EscalatedSetting.set('agent_replies_notify_on_rejection', '0')

    inbound = process(agent_email(agent_address, from_email: 'x@evil.test'))

    expect(inbound.status).to eq('rejected')
    expect(rejection_notices).to eq(0)
  end

  it 'reserves agent addresses while the feature is off' do
    agent_replies[:enabled] = false

    inbound = process(agent_email(agent_address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_INVALID_ADDRESS)
    expect(Escalated::Ticket.count).to eq(1)
    expect(Escalated::Reply.where(ticket_id: ticket.id).count).to eq(0)
  end

  it 'reserves agent addresses without an inbound secret' do
    address = agent_address
    allow(Escalated.configuration).to receive(:email_inbound_secret).and_return(nil)

    inbound = process(agent_email(address))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq(described_class::REJECT_INVALID_ADDRESS)
    expect(Escalated::Ticket.count).to eq(1)
    expect(Escalated::Reply.count).to eq(0)
  end

  it 'lets the admin setting switch agent replies on over config' do
    agent_replies[:enabled] = false
    Escalated::EscalatedSetting.set('agent_replies_enabled', '1')

    expect(process(agent_email(agent_address)).status).to eq('processed')
    expect(Escalated::Reply.count).to eq(1)
  end

  it 'leaves a resolved ticket resolved after an agent reply by default' do
    ticket.update!(status: :resolved, resolved_at: Time.current)

    process(agent_email(agent_address))

    expect(ticket.reload).to be_resolved
  end

  it 'refuses a #note from an agent without the internal note permission while roles are on' do
    allow(Escalated::Support::AccessFeatures).to receive(:roles_permissions?).and_return(true)
    allow(Escalated::AccessControl).to receive(:permission_slugs).with(agent.id).and_return(['reply.create'])

    inbound = process(agent_email(agent_address, body_text: "#note\nInternal only."))

    expect(inbound.status).to eq('rejected')
    expect(inbound.error_message).to eq('no_access')
    expect(process(agent_email(agent_address)).status).to eq('processed')
  end
end
