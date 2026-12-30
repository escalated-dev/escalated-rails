# frozen_string_literal: true

require 'rails_helper'

# A From header may carry no display name: "bob@example.com",
# "<bob@example.com>" or '"" <bob@example.com>'. Every adapter must read the
# address without its brackets and report no name.
RSpec.describe Escalated::Mail::Adapters::BaseAdapter, '#parse_email_address' do
  def json_request(body)
    ActionDispatch::Request.new(
      Rack::MockRequest.env_for('/', method: 'POST', input: body.to_json, 'CONTENT_TYPE' => 'application/json')
    )
  end

  def form_request(params)
    ActionDispatch::Request.new(Rack::MockRequest.env_for('/', method: 'POST', params: params))
  end

  ['bob@example.com', '<bob@example.com>', '"" <bob@example.com>', ' <Bob@Example.com> '].each do |from|
    context "with From #{from.inspect}" do
      it 'gives the bare address and no name from Mailgun' do
        message = Escalated::Mail::Adapters::MailgunAdapter.new.parse_request(
          form_request('from' => from, 'recipient' => 'support@d.test', 'subject' => 'x', 'body-plain' => 'x')
        )

        expect([message.from_email, message.from_name]).to eq(['bob@example.com', nil])
      end

      it 'gives the bare address and no name from SES' do
        ses_message = {
          'mail' => {
            'source' => 'bounce@relay.example.net',
            'destination' => ['support@d.test'],
            'headers' => [{ 'name' => 'From', 'value' => from }, { 'name' => 'Subject', 'value' => 'x' }]
          }
        }
        message = Escalated::Mail::Adapters::SesAdapter.new.parse_request(
          json_request('Type' => 'Notification', 'Message' => ses_message.to_json)
        )

        expect([message.from_email, message.from_name]).to eq(['bob@example.com', nil])
      end

      it 'gives the bare address and no name from Postmark without FromFull' do
        message = Escalated::Mail::Adapters::PostmarkAdapter.new.parse_request(
          json_request('From' => from, 'FromName' => '', 'To' => 'support@d.test', 'Subject' => 'x', 'TextBody' => 'x')
        )

        expect([message.from_email, message.from_name]).to eq(['bob@example.com', nil])
      end
    end
  end

  it 'keeps a display name' do
    message = Escalated::Mail::Adapters::MailgunAdapter.new.parse_request(
      form_request('from' => '"Bob Smith" <bob@example.com>', 'recipient' => 'support@d.test', 'subject' => 'x')
    )

    expect([message.from_email, message.from_name]).to eq(['bob@example.com', 'Bob Smith'])
  end

  it 'names no sender when From lists several mailboxes' do
    from = 'mallory@example.net, <bob@example.com>'
    mailgun = Escalated::Mail::Adapters::MailgunAdapter.new.parse_request(
      form_request('from' => from, 'sender' => 'mallory@example.net', 'recipient' => 'support@d.test')
    )
    postmark = Escalated::Mail::Adapters::PostmarkAdapter.new.parse_request(
      json_request('From' => from, 'FromFull' => { 'Email' => 'bob@example.com', 'Name' => 'Bob' },
                   'To' => 'support@d.test')
    )
    ses_message = { 'mail' => { 'source' => 'mallory@example.net', 'destination' => ['support@d.test'],
                                'headers' => [{ 'name' => 'From', 'value' => 'mallory@example.net' },
                                              { 'name' => 'From', 'value' => 'bob@example.com' }] } }
    ses = Escalated::Mail::Adapters::SesAdapter.new.parse_request(
      json_request('Type' => 'Notification', 'Message' => ses_message.to_json)
    )

    expect([mailgun, postmark, ses].map(&:from_email)).to eq(['', '', ''])
    expect([mailgun, postmark, ses]).to all(be_valid)
  end
end
