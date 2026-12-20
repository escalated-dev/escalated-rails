# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

# Attachments on inbound mail, end to end: the SES adapter parses the message
# (from S3 or inline) and InboundEmailService saves the files.
RSpec.describe Escalated::Services::InboundEmailService do
  let(:domain) { 'support.example.com' }
  let(:bucket) { 'mail-bucket' }
  let(:object_url) { "https://#{bucket}.s3.us-east-1.amazonaws.com/inbound/message-1" }
  let(:s3_action) { { 'type' => 'S3', 'bucketName' => bucket, 'objectKey' => 'inbound/message-1' } }

  before do
    allow(Escalated.configuration).to receive_messages(
      inbound_email_enabled: true, notification_channels: [], webhook_url: nil,
      email_inbound_secret: nil, email_domain: domain
    )
    WebMock.enable!
    WebMock.disable_net_connect!(allow_localhost: true)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('ESCALATED_SES_S3_BUCKET', nil).and_return(bucket)
    allow(ENV).to receive(:[]).and_call_original
    { 'KEY' => 'testkey', 'SECRET' => 'testsecret', 'REGION' => 'us-east-1' }.each do |key, value|
      allow(ENV).to receive(:[]).with("ESCALATED_SES_S3_#{key}").and_return(value)
    end
  end

  after { WebMock.disable! }

  def raw_mail(files, subject: 'Question')
    mail = Mail.new
    mail.from = 'owner@example.com'
    mail.to = "support@#{domain}"
    mail.subject = subject
    mail.message_id = "<#{SecureRandom.hex(8)}@mail.example.net>"
    mail.text_part = Mail::Part.new(body: 'Hello')
    files.each { |name, data| mail.attachments[name] = data }
    mail.to_s
  end

  def ses_message(raw, action:, inline: false)
    body = {
      'mail' => { 'source' => 'owner@example.com', 'destination' => ["support@#{domain}"],
                  'messageId' => SecureRandom.hex(8),
                  'commonHeaders' => { 'subject' => Mail.read_from_string(raw).subject } },
      'receipt' => { 'action' => action },
      'content' => (Base64.strict_encode64(raw) if inline)
    }
    request = Struct.new(:raw_post).new({ 'Type' => 'Notification', 'Message' => body.to_json }.to_json)
    Escalated::Mail::Adapters::SesAdapter.new.parse_request(request)
  end

  def from_s3(raw)
    stub_request(:get, object_url).to_return(body: raw)
    ses_message(raw, action: s3_action)
  end

  def saved(attachable)
    attachable.attachments.order(:id).map { |attachment| [attachment.filename, attachment.file.download] }
  end

  it 'saves the attachments of SES mail stored in S3 on the new ticket' do
    inbound = described_class.process(from_s3(raw_mail({ 'report.pdf' => '%PDF-1.4 report' })), adapter_name: 'ses')

    expect(inbound.ticket.description).to eq('Hello')
    expect(saved(inbound.ticket)).to eq([['report.pdf', '%PDF-1.4 report']])
    expect(inbound.ticket.attachments.first.content_type).to eq('application/pdf')
  end

  it 'saves the attachments of an emailed reply on the reply' do
    ticket = create(:escalated_ticket, requester: create(:user, email: 'owner@example.com'))
    raw = raw_mail({ 'notes.txt' => 'more detail' }, subject: "RE: [#{ticket.reference}] Question")

    inbound = described_class.process(ses_message(raw, action: { 'type' => 'SNS', 'encoding' => 'BASE64' },
                                                       inline: true), adapter_name: 'ses')

    expect(inbound.reply).to be_present
    expect(saved(inbound.reply)).to eq([['notes.txt', 'more detail']])
  end

  it 'skips files over the size, type and count limits and still opens the ticket' do
    allow(Escalated.configuration).to receive_messages(max_attachments: 2, max_attachment_size_kb: 1)
    raw = raw_mail({ 'big.pdf' => 'x' * 2048, 'run.sh' => 'echo hi', 'tool.exe' => 'MZ',
                     'a.pdf' => '%PDF a', 'b.txt' => 'b', 'c.pdf' => '%PDF c' })

    inbound = described_class.process(from_s3(raw), adapter_name: 'ses')

    expect(inbound.status).to eq('processed')
    # The mail gem orders parts by type, so which two of the three allowed
    # files come first is its choice.
    names = saved(inbound.ticket).map(&:first)
    expect(names.size).to eq(2)
    expect(names).to all(be_in(%w[a.pdf b.txt c.pdf]))
  end
end
