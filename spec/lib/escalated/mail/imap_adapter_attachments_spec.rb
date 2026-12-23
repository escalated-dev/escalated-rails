# frozen_string_literal: true

require 'rails_helper'
require 'net/imap'

# Attachments on mail polled over IMAP: the adapter reads the MIME parts of
# the fetched message and InboundEmailService saves the files.
RSpec.describe Escalated::Mail::Adapters::ImapAdapter do
  let(:domain) { 'support.example.com' }
  let(:imap) { instance_double(Net::IMAP) }

  before do
    allow(Escalated.configuration).to receive_messages(
      inbound_email_enabled: true, notification_channels: [], webhook_url: nil,
      email_inbound_secret: nil, email_domain: domain,
      imap_host: 'imap.example.com', imap_port: 993, imap_encryption: :ssl,
      imap_username: 'support', imap_password: 'secret', imap_mailbox: 'INBOX'
    )
    allow(Net::IMAP).to receive(:new).and_return(imap)
    allow(imap).to receive_messages(login: nil, select: nil, logout: nil, disconnect: nil, uid_store: nil,
                                    uid_search: [7])
  end

  def raw_mail(files, subject: 'Question', html: false)
    mail = Mail.new
    mail.from = 'Owner <owner@example.com>'
    mail.to = "support@#{domain}"
    mail.subject = subject
    mail.message_id = "<#{SecureRandom.hex(8)}@mail.example.net>"
    mail.text_part = Mail::Part.new(body: 'Hello from IMAP')
    mail.html_part = Mail::Part.new(content_type: 'text/html; charset=UTF-8', body: '<p>Hello from IMAP</p>') if html
    files.each { |name, data| mail.attachments[name] = data }
    mail.to_s
  end

  def stub_fetch(raw)
    parsed = Mail.read_from_string(raw)
    envelope = Net::IMAP::Envelope.new(
      nil, parsed.subject,
      [Net::IMAP::Address.new('Owner', nil, 'owner', 'example.com')], nil, nil,
      [Net::IMAP::Address.new(nil, nil, 'support', domain)], nil, nil,
      nil, parsed.message_id && "<#{parsed.message_id}>"
    )
    header, body = raw.split(/\r?\n\r?\n/, 2)
    attrs = { 'ENVELOPE' => envelope, 'BODY[HEADER]' => "#{header}\r\n\r\n", 'BODY[TEXT]' => body, 'RFC822' => raw }
    allow(imap).to receive(:uid_fetch).with(7, anything).and_return([Struct.new(:attr).new(attrs)])
  end

  def fetched(raw)
    stub_fetch(raw)
    messages = described_class.new.fetch_messages
    expect(messages.size).to eq(1)
    messages.first
  end

  def saved(attachable)
    attachable.attachments.order(:id).map { |attachment| [attachment.filename, attachment.file.download] }
  end

  it 'reads the attachments of the fetched message and keeps the text part as the body' do
    message = fetched(raw_mail({ 'notes.txt' => 'attached notes', 'report.pdf' => '%PDF-1.4 report' }, html: true))

    expect(message.body_text).to eq('Hello from IMAP')
    expect(message.body_html).to eq('<p>Hello from IMAP</p>')
    expect(message.attachments.pluck(:filename)).to contain_exactly('notes.txt', 'report.pdf')
    pdf = message.attachments.find { |file| file[:filename] == 'report.pdf' }
    expect(pdf).to include(content_type: 'application/pdf', data: '%PDF-1.4 report')
  end

  it 'saves the attachments of polled mail on the new ticket' do
    inbound = Escalated::Services::InboundEmailService.process(
      fetched(raw_mail({ 'report.pdf' => '%PDF-1.4 report' })), adapter_name: 'imap'
    )

    expect(inbound.ticket.description).to eq('Hello from IMAP')
    expect(saved(inbound.ticket)).to eq([['report.pdf', '%PDF-1.4 report']])
  end

  it 'saves the attachments of an emailed reply on the reply' do
    ticket = create(:escalated_ticket, requester: create(:user, email: 'owner@example.com'))
    raw = raw_mail({ 'shot.png' => "\x89PNG shot".b }, subject: "RE: [#{ticket.reference}] Question")

    inbound = Escalated::Services::InboundEmailService.process(fetched(raw), adapter_name: 'imap')

    expect(inbound.reply).to be_present
    expect(saved(inbound.reply)).to eq([['shot.png', "\x89PNG shot".b]])
  end

  it 'skips files over the limits and still opens the ticket' do
    allow(Escalated.configuration).to receive_messages(max_attachments: 1, max_attachment_size_kb: 1)
    raw = raw_mail({ 'big.pdf' => 'x' * 2048, 'run.sh' => 'echo hi', 'ok.pdf' => '%PDF ok' })

    inbound = Escalated::Services::InboundEmailService.process(fetched(raw), adapter_name: 'imap')

    expect(inbound.status).to eq('processed')
    expect(saved(inbound.ticket)).to eq([['ok.pdf', '%PDF ok']])
  end

  it 'uses the HTML part, not the raw MIME text, for a message with no text part' do
    mail = Mail.new
    mail.from = 'owner@example.com'
    mail.to = "support@#{domain}"
    mail.subject = 'HTML only'
    mail.message_id = '<html-only@mail.example.net>'
    mail.html_part = Mail::Part.new(content_type: 'text/html; charset=UTF-8', body: '<p>Only HTML</p>')
    mail.attachments['report.pdf'] = '%PDF-1.4 report'

    message = fetched(mail.to_s)

    expect(message.body_text).to be_nil
    expect(message.body_html).to eq('<p>Only HTML</p>')
    expect(message.attachments.pluck(:filename)).to eq(['report.pdf'])
  end

  it 'reads a plain message with no MIME parts as the body with no attachments' do
    raw = "From: owner@example.com\r\nTo: support@#{domain}\r\nSubject: Plain\r\n" \
          "Message-ID: <plain@mail.example.net>\r\n\r\nJust text\r\n"

    message = fetched(raw)

    expect(message.body_text.strip).to eq('Just text')
    expect(message.attachments).to eq([])
  end
end
