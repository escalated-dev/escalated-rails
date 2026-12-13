# frozen_string_literal: true

require 'rails_helper'

# reopen_on_reply (what an emailed reply does to a resolved or closed ticket,
# set separately for requester and agent replies) and cutting quoted history
# from a requester's emailed reply.
RSpec.describe Escalated::Services::InboundEmailService do
  let(:secret) { 'test-secret' }
  let(:domain) { 'support.example.com' }
  let(:reopen_on_reply) { {} }
  let(:strip_quoted) { false }
  let(:customer) { create(:user, email: 'sam@customer.test') }
  let(:agent) { create(:user, :agent, email: 'dana@example.com') }

  before do
    allow(Escalated.configuration).to receive_messages(
      inbound_email_enabled: true,
      notification_channels: [],
      webhook_url: nil,
      email_inbound_secret: secret,
      email_domain: domain,
      agent_replies: { enabled: true, trusted_authserv_ids: ['mx.test'] }
    )
    allow(Escalated.configuration).to receive(:reopen_on_reply) { reopen_on_reply }
    allow(Escalated.configuration).to receive(:strip_quoted_requester_replies) { strip_quoted }
  end

  def ticket_in(status)
    create(:escalated_ticket, requester: customer).tap { |ticket| ticket.update_column(:status, status) }
  end

  def emailed_reply(kind, ticket, body: 'One more thing.')
    agent_kind = kind == :agent
    to = if agent_kind
           Escalated::Mail::MessageIdUtil.build_agent_reply_to(ticket.id, agent.id, secret, domain)
         else
           Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, domain)
         end
    from_domain = agent_kind ? 'example.com' : 'customer.test'

    inbound = described_class.process(Escalated::Mail::InboundMessage.new(
                                        from_email: agent_kind ? 'dana@example.com' : 'sam@customer.test',
                                        to_email: to, subject: 'RE: hello', body_text: body,
                                        message_id: "<#{SecureRandom.hex(8)}@mail.test>",
                                        authentication: Escalated::Mail::SenderAuthentication.from_authentication_results(
                                          "mx.test; dmarc=pass header.from=#{from_domain}"
                                        )
                                      ), adapter_name: 'mailgun')

    expect(inbound.status).to eq('processed')
    expect(Escalated::Reply.where(ticket_id: ticket.id).count).to eq(1)
    inbound
  end

  describe 'reopen_on_reply' do
    [
      [:requester, 'always', :resolved, 'reopened'],
      [:requester, 'always', :closed, 'reopened'],
      [:requester, 'resolved_only', :resolved, 'reopened'],
      [:requester, 'resolved_only', :closed, 'closed'],
      [:requester, 'never', :resolved, 'resolved'],
      [:requester, 'never', :closed, 'closed'],
      [:agent, 'always', :resolved, 'reopened'],
      [:agent, 'always', :closed, 'reopened'],
      [:agent, 'resolved_only', :resolved, 'reopened'],
      [:agent, 'resolved_only', :closed, 'closed'],
      [:agent, 'never', :resolved, 'resolved'],
      [:agent, 'never', :closed, 'closed']
    ].each do |kind, mode, from, expected|
      it "follows #{kind}: #{mode} for a #{from} ticket" do
        reopen_on_reply[kind] = mode
        ticket = ticket_in(from)

        emailed_reply(kind, ticket)

        expect(ticket.reload.status).to eq(expected)
      end
    end

    it 'reopens on requester replies and leaves agent replies alone by default' do
      requester_ticket = ticket_in(:closed)
      agent_ticket = ticket_in(:resolved)

      emailed_reply(:requester, requester_ticket)
      emailed_reply(:agent, agent_ticket)

      expect(requester_ticket.reload.status).to eq('reopened')
      expect(agent_ticket.reload.status).to eq('resolved')
    end

    it 'falls back to the defaults when config holds an unknown value or no key at all' do
      reopen_on_reply[:requester] = 'sometimes'
      requester_ticket = ticket_in(:resolved)
      agent_ticket = ticket_in(:resolved)

      emailed_reply(:requester, requester_ticket)
      emailed_reply(:agent, agent_ticket)

      expect(requester_ticket.reload.status).to eq('reopened')
      expect(agent_ticket.reload.status).to eq('resolved')
    end

    [
      [:requester, 'always', 'never', 'resolved'],
      [:agent, 'never', 'always', 'reopened']
    ].each do |kind, configured, saved, expected|
      it "lets the admin setting override config (#{kind}: config #{configured}, setting #{saved})" do
        reopen_on_reply[kind] = configured
        Escalated::EscalatedSetting.set("reopen_on_#{kind}_reply", saved)
        ticket = ticket_in(:resolved)

        emailed_reply(kind, ticket)

        expect(ticket.reload.status).to eq(expected)
      end
    end

    it 'does not reopen for an internal note sent by email' do
      reopen_on_reply[:agent] = 'always'
      ticket = ticket_in(:resolved)

      emailed_reply(:agent, ticket, body: "#note\nChecked the logs.")

      expect(ticket.reload.status).to eq('resolved')
      expect(Escalated::Reply.sole.is_internal).to be(true)
    end
  end

  describe 'quoted history in a requester reply' do
    let(:body) do
      File.read(File.expand_path('../../fixtures/email_replies/apple-ios.txt', __dir__), mode: 'rb')
          .force_encoding('UTF-8')
    end

    it 'keeps a requester reply whole by default, as before' do
      inbound = emailed_reply(:requester, ticket_in(:open), body: body)

      expect(inbound.reply.body).to eq(body)
    end

    it 'cuts quoted history from a requester reply when turned on in config' do
      allow(Escalated.configuration).to receive(:strip_quoted_requester_replies).and_return(true)

      inbound = emailed_reply(:requester, ticket_in(:open), body: body)

      expect(inbound.reply.body).to eq("Thanks, that fixed it.\n\nSent from my iPhone")
    end

    it 'cuts quoted history from a requester reply when turned on in Settings' do
      Escalated::EscalatedSetting.set('strip_quoted_requester_replies', '1')

      inbound = emailed_reply(:requester, ticket_in(:open), body: body)

      expect(inbound.reply.body).to eq("Thanks, that fixed it.\n\nSent from my iPhone")
    end

    it 'opens a new ticket from a forwarded message with its quoted history intact' do
      allow(Escalated.configuration).to receive(:strip_quoted_requester_replies).and_return(true)
      forwarded = "Please look at this.\n\n-----Original Message-----\nFrom: Vendor\nSent: Monday\n\nThe order is late."

      inbound = described_class.process(Escalated::Mail::InboundMessage.new(
                                          from_email: 'sam@customer.test', to_email: "support@#{domain}",
                                          subject: 'FW: late order', body_text: forwarded,
                                          message_id: "<#{SecureRandom.hex(8)}@mail.test>"
                                        ), adapter_name: 'mailgun')

      expect(inbound.ticket.description).to eq(forwarded)
    end
  end

  it 'accepts an HTML-only reply and sanitizes it' do
    ticket = ticket_in(:open)
    to = Escalated::Mail::MessageIdUtil.build_reply_to(ticket.id, secret, domain)

    inbound = described_class.process(Escalated::Mail::InboundMessage.new(
                                        from_email: 'sam@customer.test', to_email: to, subject: 'RE: hello',
                                        body_html: '<p>Still <b>broken</b></p><script>alert(1)</script>',
                                        message_id: "<#{SecureRandom.hex(8)}@mail.test>"
                                      ), adapter_name: 'mailgun')

    expect(inbound.status).to eq('processed')
    expect(inbound.reply.body).to include('<b>broken</b>')
    expect(inbound.reply.body).not_to include('<script>')
  end
end
