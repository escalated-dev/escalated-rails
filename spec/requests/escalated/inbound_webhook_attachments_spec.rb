# frozen_string_literal: true

require 'rails_helper'
require 'base64'

# Attachments posted by the Postmark and Mailgun inbound webhooks are saved
# on the new ticket or the reply, within the same limits as SES mail.
RSpec.describe 'Inbound email webhook attachments', type: :request do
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

  def saved(attachable)
    attachable.attachments.order(:id).map { |attachment| [attachment.filename, attachment.file.download] }
  end

  def created_ticket
    Escalated::Ticket.unscoped.find(response.parsed_body['ticket_id'])
  end

  describe 'Postmark' do
    def postmark_file(name, data, content_type, content_id: '')
      { Name: name, Content: Base64.strict_encode64(data), ContentType: content_type,
        ContentLength: data.bytesize, ContentID: content_id }
    end

    def post_postmark(attachments, subject: 'Printer on fire', from: 'bob@example.com')
      post '/support/inbound/postmark',
           params: {
             From: from, FromName: 'Bob', FromFull: { Email: from, Name: 'Bob' },
             To: 'support@example.com', ToFull: [{ Email: 'support@example.com', Name: '' }],
             Subject: subject, TextBody: 'Please help.',
             MessageID: SecureRandom.uuid, Headers: [], Attachments: attachments
           }.to_json,
           headers: { 'CONTENT_TYPE' => 'application/json', 'X-Postmark-Token' => postmark_token }
    end

    it 'saves base64 attachments, inline images included, on the new ticket' do
      post_postmark([
                      postmark_file('report.pdf', '%PDF-1.4 report', 'application/pdf'),
                      postmark_file('logo.png', "\x89PNG data".b, 'image/png', content_id: 'logo@01'),
                      postmark_file('notes.txt', 'notes', 'text/plain; charset=utf-8')
                    ])

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['status']).to eq('processed')
      expect(created_ticket.description).to eq('Please help.')
      expect(saved(created_ticket)).to eq([['report.pdf', '%PDF-1.4 report'], ['logo.png', "\x89PNG data".b],
                                           ['notes.txt', 'notes']])
      expect(created_ticket.attachments.order(:id).map(&:content_type))
        .to eq(%w[application/pdf image/png text/plain])
    end

    it 'saves the attachments of an emailed reply on the reply' do
      ticket = create(:escalated_ticket, requester: create(:user, email: 'owner@example.com'))

      post_postmark([postmark_file('more.pdf', '%PDF more', 'application/pdf')],
                    subject: "RE: [#{ticket.reference}] Printer on fire", from: 'owner@example.com')

      reply = Escalated::Reply.find(response.parsed_body['reply_id'])
      expect(reply.ticket_id).to eq(ticket.id)
      expect(saved(reply)).to eq([['more.pdf', '%PDF more']])
    end

    it 'skips files over the limits, strips paths from names and still opens the ticket' do
      allow(Escalated.configuration).to receive_messages(max_attachments: 2, max_attachment_size_kb: 1)

      post_postmark([
                      postmark_file('big.pdf', 'x' * 2048, 'application/pdf'),
                      postmark_file('run.sh', 'echo hi', 'text/plain'),
                      postmark_file('tool.zip', 'PK', 'application/x-msdownload'),
                      postmark_file('../../etc/a.pdf', '%PDF a', 'application/pdf'),
                      postmark_file('b.txt', 'b', 'text/plain'),
                      postmark_file('c.pdf', '%PDF c', 'application/pdf')
                    ])

      expect(response.parsed_body['status']).to eq('processed')
      expect(saved(created_ticket)).to eq([['a.pdf', '%PDF a'], ['b.txt', 'b']])
    end

    it 'ignores malformed entries in the Attachments array' do
      post_postmark(['nope', { Name: 'empty.pdf', ContentType: 'application/pdf' }])

      expect(response.parsed_body['status']).to eq('processed')
      expect(created_ticket.attachments).to be_empty
    end
  end

  describe 'Mailgun' do
    def mailgun_file(name, data, content_type)
      Rack::Test::UploadedFile.new(StringIO.new(data), content_type, original_filename: name)
    end

    def post_mailgun(files, subject: 'Printer on fire', from: 'Jane Doe <jane@example.com>')
      timestamp = Time.current.to_i.to_s
      token = SecureRandom.hex(16)
      params = {
        timestamp: timestamp, token: token,
        signature: OpenSSL::HMAC.hexdigest('SHA256', signing_key, "#{timestamp}#{token}"),
        from: from, recipient: 'support@example.com', subject: subject,
        'body-plain' => 'Please help.', 'Message-Id' => "<#{SecureRandom.hex(8)}@mail.example.com>",
        'attachment-count' => files.size.to_s
      }
      files.each_with_index { |file, index| params["attachment-#{index + 1}"] = file }

      post '/support/inbound/mailgun', params: params
    end

    it 'saves attachment-N files on the new ticket in order' do
      files = (1..10).map { |n| mailgun_file("file#{n}.txt", "body #{n}", 'text/plain') }
      allow(Escalated.configuration).to receive_messages(max_attachments: 10)

      post_mailgun(files)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['status']).to eq('processed')
      expect(saved(created_ticket)).to eq((1..10).map { |n| ["file#{n}.txt", "body #{n}"] })
    end

    it 'saves the attachments of an emailed reply on the reply' do
      ticket = create(:escalated_ticket, requester: create(:user, email: 'owner@example.com'))

      post_mailgun([mailgun_file('shot.png', "\x89PNG shot".b, 'image/png')],
                   subject: "RE: [#{ticket.reference}] Printer on fire", from: 'owner@example.com')

      reply = Escalated::Reply.find(response.parsed_body['reply_id'])
      expect(saved(reply)).to eq([['shot.png', "\x89PNG shot".b]])
      expect(reply.attachments.first.content_type).to eq('image/png')
    end

    it 'skips files over the limits and still opens the ticket' do
      allow(Escalated.configuration).to receive_messages(max_attachments: 1, max_attachment_size_kb: 1)

      post_mailgun([
                     mailgun_file('big.pdf', 'x' * 2048, 'application/pdf'),
                     mailgun_file('setup.exe', 'MZ', 'application/pdf'),
                     mailgun_file('ok.pdf', '%PDF ok', 'application/pdf'),
                     mailgun_file('late.pdf', '%PDF late', 'application/pdf')
                   ])

      expect(response.parsed_body['status']).to eq('processed')
      expect(saved(created_ticket)).to eq([['ok.pdf', '%PDF ok']])
    end
  end
end
