# frozen_string_literal: true

require 'rails_helper'
require 'webmock/rspec'

# Agent replies by email trust the SES receipt verdicts because they arrive in
# a notification Amazon signed, so a POST that merely names the right topic
# must not get through.
RSpec.describe Escalated::Mail::Adapters::SesAdapter do
  let(:topic) { 'arn:aws:sns:us-east-1:123456789012:escalated-inbound' }
  let(:cert_url) { 'https://sns.us-east-1.amazonaws.com/SimpleNotificationService-abc123.pem' }
  let(:key) { OpenSSL::PKey::RSA.new(2048) }
  let(:certificate) do
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=sns.amazonaws.com')
    cert.public_key = key.public_key
    cert.not_before = 1.day.ago
    cert.not_after = 1.day.from_now
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    cert
  end

  before do
    WebMock.enable!
    WebMock.disable_net_connect!(allow_localhost: true)
    Rails.cache.clear
    allow(Escalated.configuration).to receive(:ses_topic_arn).and_return(topic)
  end

  after do
    Rails.cache.clear
    WebMock.allow_net_connect!
    WebMock.disable!
  end

  def notification(overrides = {})
    message = {
      'mail' => { 'source' => 'agent@example.com', 'commonHeaders' => { 'from' => ['agent@example.com'] } },
      'receipt' => { 'dmarcVerdict' => { 'status' => 'PASS' } }
    }
    {
      'Type' => 'Notification',
      'MessageId' => '22b80b92-fdea-4c2c-8f9d-bdfb0c7bf324',
      'TopicArn' => topic,
      'Message' => message.to_json,
      'Timestamp' => '2026-12-11T12:00:00.000Z'
    }.merge(overrides)
  end

  def canonical(payload)
    keys = if payload['Type'] == 'Notification'
             %w[Message MessageId Subject Timestamp TopicArn Type]
           else
             %w[Message MessageId SubscribeURL Timestamp Token TopicArn Type]
           end
    keys.select { |k| payload.key?(k) }.map { |k| "#{k}\n#{payload[k]}\n" }.join
  end

  def sign(payload, signer: key, version: '1')
    payload = payload.merge('SignatureVersion' => version, 'SigningCertURL' => cert_url)
    digest = version == '1' ? OpenSSL::Digest.new('SHA1') : OpenSSL::Digest.new('SHA256')
    payload.merge('Signature' => Base64.strict_encode64(signer.sign(digest, canonical(payload))))
  end

  def verify(payload)
    request = ActionDispatch::Request.new(
      Rack::MockRequest.env_for('/', method: 'POST', input: payload.to_json, 'CONTENT_TYPE' => 'application/json')
    )
    described_class.new.verify_request(request)
  end

  def stub_cert(status: 200, body: certificate.to_pem)
    stub_request(:get, cert_url).to_return(status: status, body: body)
  end

  %w[1 2].each do |version|
    it "accepts a notification signed with SignatureVersion #{version}" do
      stub = stub_cert
      expect(verify(sign(notification, version: version))).to be(true)
      expect(stub).to have_been_requested.once
    end
  end

  it 'accepts a signed subscription confirmation' do
    stub_cert
    payload = sign(
      {
        'Type' => 'SubscriptionConfirmation', 'MessageId' => '165545c9', 'Token' => '2336412f37',
        'TopicArn' => topic, 'Message' => 'You have chosen to subscribe.',
        'SubscribeURL' => 'https://sns.us-east-1.amazonaws.com/?Action=ConfirmSubscription&Token=2336412f37',
        'Timestamp' => '2026-12-11T12:00:00.000Z'
      }
    )
    expect(verify(payload)).to be(true)
  end

  it 'rejects an unsigned notification that names the right topic' do
    stub = stub_cert
    expect(verify(notification)).to be(false)
    expect(stub).not_to have_been_requested
  end

  it 'rejects a notification signed by another key' do
    stub_cert
    expect(verify(sign(notification, signer: OpenSSL::PKey::RSA.new(2048)))).to be(false)
  end

  it 'rejects a notification changed after signing' do
    stub_cert
    payload = sign(notification)
    payload['Message'] = payload['Message'].sub('PASS', 'FAIL')
    expect(verify(payload)).to be(false)
  end

  [
    'http://sns.us-east-1.amazonaws.com/cert.pem',
    'https://sns.us-east-1.amazonaws.com.evil.test/cert.pem',
    'https://evil.test/cert.pem',
    'https://sns.us-east-1.amazonaws.com/cert.txt',
    'https://user@sns.us-east-1.amazonaws.com/cert.pem',
    'https://sns.us-east-1.amazonaws.com:8443/cert.pem'
  ].each do |url|
    it "never fetches a certificate from #{url}" do
      expect(verify(sign(notification).merge('SigningCertURL' => url))).to be(false)
      expect(WebMock).not_to have_requested(:get, url)
    end
  end

  it 'rejects an unknown signature version' do
    stub_cert
    expect(verify(sign(notification).merge('SignatureVersion' => '3'))).to be(false)
  end

  it 'rejects when the certificate cannot be fetched' do
    stub_cert(status: 404, body: '')
    expect(verify(sign(notification))).to be(false)
  end

  it 'does not follow a redirect for the certificate' do
    stub_request(:get, cert_url).to_return(status: 302, headers: { 'Location' => 'https://evil.test/cert.pem' })
    expect(verify(sign(notification))).to be(false)
    expect(WebMock).not_to have_requested(:get, 'https://evil.test/cert.pem')
  end

  it 'still rejects a topic mismatch' do
    stub_cert
    expect(verify(sign(notification('TopicArn' => 'arn:aws:sns:us-east-1:1:other')))).to be(false)
  end
end
