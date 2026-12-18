# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

RSpec.describe Escalated::Mail::Adapters::SesAdapter do
  let(:bucket) { 'mail.example.org' }
  let(:action) { { 'type' => 'S3', 'bucketName' => bucket, 'objectKey' => 'mail/a +b' } }
  let(:raw) { "Subject: hi\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\nHello" }
  let(:url) { 'https://s3.us-east-1.amazonaws.com/mail.example.org/mail/a%20%2Bb' }

  before do
    WebMock.enable!
    WebMock.disable_net_connect!(allow_localhost: true)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('ESCALATED_SES_S3_BUCKET', nil).and_return(bucket)
    allow(ENV).to receive(:[]).and_call_original
    { 'KEY' => 'testkey', 'SECRET' => 'testsecret',
      'SESSION_TOKEN' => 'temporary', 'REGION' => 'us-east-1' }.each do |key, value|
      allow(ENV).to receive(:[]).with("ESCALATED_SES_S3_#{key}").and_return(value)
    end
  end

  after { WebMock.disable! }

  def parse(receipt_action, content = nil)
    body = { 'mail' => { 'source' => 'user@example.org' }, 'receipt' => { 'action' => receipt_action },
             'content' => content }
    request = Struct.new(:raw_post).new({ 'Type' => 'Notification', 'Message' => body.to_json }.to_json)
    described_class.new.parse_request(request)
  end

  it 'decodes Base64 before MIME parsing' do
    expect(parse({ 'encoding' => 'BASE64' }, Base64.strict_encode64(raw)).body_text).to eq('Hello')
  end

  it 'signs the exact S3 object with temporary credentials and parses MIME' do
    # Expected signature from the AWS SDK for this fixed request.
    allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 18))
    signature = '0b9bbbbc16892bd6d367398b2c4feb3cbe2fc5d78a95f9c491e944beaa8143d5'
    stub_request(:get, url).with(headers: { 'Authorization' => /Signature=#{signature}/,
                                            'X-Amz-Security-Token' => 'temporary' }).to_return(body: raw)
    expect(parse(action).body_text).to eq('Hello')
  end

  it 'avoids reads when inline or outside the configured bucket' do
    expect(parse(action, raw).body_text).to eq('Hello')
    expect(parse(action.merge('bucketName' => 'other')).body_text).to eq('')
  end

  [206, 302, 403, 503].each do |code|
    it "rejects HTTP #{code} for the webhook to retry" do
      stub_request(:get, url).to_return(status: code, body: raw)
      expect { parse(action) }.to raise_error(RuntimeError, /S3/)
    end
  end

  it 'rejects a stream that exceeds the limit' do
    stub_const('Escalated::Mail::SesStorage::MAX_BYTES', 3)
    stub_request(:get, url).to_return(body: raw)
    expect { parse(action) }.to raise_error(RuntimeError, /S3/)
  end

  it 'rejects a short read' do
    stub_request(:get, url).to_return(body: 'x', headers: { 'Content-Length' => '2' })
    expect { parse(action) }.to raise_error(RuntimeError, /S3/)
  end
end
