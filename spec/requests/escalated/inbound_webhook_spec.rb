# frozen_string_literal: true

require 'rails_helper'

# The mail adapters live under lib/, which Rails does not autoload, so the
# webhook only works when lib/escalated.rb requires them.
RSpec.describe 'Inbound email webhook', type: :request do
  let(:signing_key) { 'mailgun-key' }
  let(:postmark_token) { 'postmark-token' }

  before do
    allow(Escalated.configuration).to receive_messages(
      notification_channels: [],
      webhook_url: nil,
      inbound_email_enabled: true,
      inbound_email_adapter: :mailgun,
      mailgun_signing_key: signing_key,
      postmark_inbound_token: postmark_token
    )
  end

  def post_mailgun(from, message_id: "<#{SecureRandom.hex(8)}@mail.example.com>")
    timestamp = Time.current.to_i.to_s
    token = SecureRandom.hex(16)

    post '/support/inbound/mailgun', params: {
      timestamp: timestamp,
      token: token,
      signature: OpenSSL::HMAC.hexdigest('SHA256', signing_key, "#{timestamp}#{token}"),
      from: from,
      recipient: 'support@example.com',
      subject: 'Printer on fire',
      'body-plain' => 'Please help.',
      'Message-Id' => message_id
    }
  end

  def created_ticket
    Escalated::Ticket.unscoped.find(response.parsed_body['ticket_id'])
  end

  it 'turns a signed Mailgun post into a ticket' do
    expect { post_mailgun('Jane Doe <jane@example.com>', message_id: '<abc123@mail.example.com>') }
      .to change(Escalated::Ticket, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['status']).to eq('processed')
  end

  # A From header with no display name must still open a ticket for the
  # sender, named by their address.
  describe 'a sender with no display name' do
    {
      'a bare address' => 'bob@example.com',
      'an address in angle brackets' => '<bob@example.com>',
      'an empty quoted name' => '"" <bob@example.com>'
    }.each do |label, from|
      it "opens one guest ticket for Mailgun's #{label}" do
        expect { post_mailgun(from) }.to change(Escalated::Ticket, :count).by(1)

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body['status']).to eq('processed')
        expect(created_ticket.guest_email).to eq('bob@example.com')
        expect(created_ticket.guest_name).to eq('bob@example.com')
        expect(Escalated::InboundEmail.last.from_email).to eq('bob@example.com')
      end
    end

    it 'opens one guest ticket for a Postmark post with an empty FromName' do
      expect do
        post '/support/inbound/postmark',
             params: {
               From: 'bob@example.com', FromName: '',
               FromFull: { Email: 'bob@example.com', Name: '' },
               To: 'support@example.com', ToFull: [{ Email: 'support@example.com', Name: '' }],
               Subject: 'Printer on fire', TextBody: 'Please help.',
               MessageID: SecureRandom.uuid, Headers: []
             }.to_json,
             headers: { 'CONTENT_TYPE' => 'application/json', 'X-Postmark-Token' => postmark_token }
      end.to change(Escalated::Ticket, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(created_ticket.guest_email).to eq('bob@example.com')
      expect(created_ticket.guest_name).to eq('bob@example.com')
    end
  end
end
