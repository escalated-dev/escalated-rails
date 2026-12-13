# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::Mail::SenderAuthentication do
  let(:google_results) do
    'mx.google.com; dkim=pass header.i=@example.com header.s=s1 header.b=abc; ' \
      'spf=pass (google.com: domain of dana@example.com designates 192.0.2.1 as permitted sender) ' \
      'smtp.mailfrom=dana@example.com; dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=example.com'
  end

  def parse(header)
    described_class.from_authentication_results(header)
  end

  it 'parses an Authentication-Results header' do
    expect(parse(google_results)).to include(
      source: 'authentication-results', authserv_id: 'mx.google.com',
      spf: 'pass', spf_domain: 'example.com',
      dkim: 'pass', dkim_domains: ['example.com'],
      dmarc: 'pass', dmarc_domain: 'example.com'
    )
  end

  it 'passes when DMARC passes for the From domain' do
    result = parse(google_results)

    expect(described_class.passes?(result, 'example.com', ['mx.google.com'])).to be(true)
    expect(described_class.passes?(result, 'other.test', ['mx.google.com'])).to be(false)
  end

  {
    'both aligned' => ['mx.test; spf=pass smtp.mailfrom=bounce.example.com; dkim=pass header.d=example.com; dmarc=none',
                       true],
    'dkim for another domain' => ['mx.test; spf=pass smtp.mailfrom=example.com; dkim=pass header.d=esp.test', false],
    'spf for another domain' => ['mx.test; spf=pass smtp.mailfrom=esp.test; dkim=pass header.d=example.com', false],
    'spf softfail' => ['mx.test; spf=softfail smtp.mailfrom=example.com; dkim=pass header.d=example.com', false],
    'no dkim' => ['mx.test; spf=pass smtp.mailfrom=example.com', false],
    'dmarc fail' => ['mx.test; spf=fail smtp.mailfrom=example.com; dkim=fail header.d=example.com; ' \
                     'dmarc=fail header.from=example.com', false],
    'one of two signatures passes' => ['mx.test; dkim=fail header.d=esp.test; dkim=pass header.d=example.com; ' \
                                       'spf=pass smtp.mailfrom=example.com', true],
    'look-alike domain' => ['mx.test; spf=pass smtp.mailfrom=notexample.com; dkim=pass header.d=notexample.com', false]
  }.each do |name, (header, passes)|
    it "passes without DMARC only when SPF and DKIM both pass aligned (#{name})" do
      expect(described_class.passes?(parse(header), 'example.com', ['mx.test'])).to be(passes)
    end
  end

  it 'fails closed without results' do
    expect(described_class.evaluate(nil, 'example.com', ['mx.google.com'])).to eq(described_class::RESULT_FAIL)
    expect(described_class.evaluate(nil, 'example.com')).to eq(described_class::RESULT_NOT_CONFIGURED)
    expect(parse('')).to be_nil
  end

  it 'trusts an Authentication-Results header only from a configured authserv-id' do
    result = parse(google_results)

    # No list: nothing says the header is our own server's, so it never passes.
    expect(described_class.evaluate(result, 'example.com')).to eq(described_class::RESULT_NOT_CONFIGURED)
    expect(described_class.passes?(result, 'example.com')).to be(false)
    # Listed, but this header names another server.
    expect(described_class.evaluate(result, 'example.com', ['mx.example.net'])).to eq(described_class::RESULT_FAIL)
    expect(described_class.evaluate(result, 'example.com', %w[mx.example.net mx.google.com]))
      .to eq(described_class::RESULT_PASS)
  end

  it 'uses SES verdicts without a trusted authserv-id' do
    pass = described_class.from_ses_receipt({ 'dmarcVerdict' => { 'status' => 'PASS' } }, 'dana@example.com')
    fail = described_class.from_ses_receipt({ 'dmarcVerdict' => { 'status' => 'FAIL' } }, 'dana@example.com')

    expect(described_class.evaluate(pass, 'example.com')).to eq(described_class::RESULT_PASS)
    expect(described_class.evaluate(fail, 'example.com')).to eq(described_class::RESULT_FAIL)
  end

  it 'reads SES receipt verdicts' do
    result = described_class.from_ses_receipt(
      { 'spfVerdict' => { 'status' => 'PASS' }, 'dkimVerdict' => { 'status' => 'PASS' },
        'dmarcVerdict' => { 'status' => 'FAIL' } },
      'bounce@example.com',
      ['v=1; a=rsa-sha256; d=example.com; s=s1; b=abc']
    )

    expect(result).to include(source: 'ses', spf: 'pass', dkim: 'pass', dmarc: 'fail',
                              spf_domain: 'example.com', dkim_domains: ['example.com'])
    expect(described_class.passes?(result, 'example.com')).to be(true)
  end

  it 'does not guess the SES DKIM domain when several signatures are present' do
    result = described_class.from_ses_receipt(
      { 'spfVerdict' => { 'status' => 'PASS' }, 'dkimVerdict' => { 'status' => 'PASS' },
        'dmarcVerdict' => { 'status' => 'GRAY' } },
      'bounce@example.com',
      ['v=1; d=example.com; b=a', 'v=1; d=esp.test; b=b']
    )

    expect(result[:dkim_domains]).to eq([])
    expect(described_class.passes?(result, 'example.com')).to be(false)
  end

  describe 'adapters' do
    let(:forged) { 'attacker.test; dmarc=pass header.from=example.com' }
    let(:real) { 'mx.receiver.test; dmarc=fail header.from=example.com' }

    def json_request(body)
      ActionDispatch::Request.new(
        Rack::MockRequest.env_for('/', method: 'POST', input: body.to_json, 'CONTENT_TYPE' => 'application/json')
      )
    end

    def form_request(params)
      ActionDispatch::Request.new(Rack::MockRequest.env_for('/', method: 'POST', params: params))
    end

    it 'trusts only the first Authentication-Results header in each adapter' do
      postmark_body = {
        'FromFull' => { 'Email' => 'dana@example.com' }, 'ToFull' => [{ 'Email' => 'support@d.test' }],
        'Subject' => 'x', 'TextBody' => 'x',
        'Headers' => [{ 'Name' => 'Authentication-Results', 'Value' => real },
                      { 'Name' => 'Authentication-Results', 'Value' => forged }]
      }
      postmark = Escalated::Mail::Adapters::PostmarkAdapter.new.parse_request(json_request(postmark_body))

      mailgun_params = {
        'from' => 'dana@example.com', 'recipient' => 'support@d.test', 'subject' => 'x', 'body-plain' => 'x',
        'message-headers' => [['Authentication-Results', real], ['Authentication-Results', forged]].to_json
      }
      mailgun = Escalated::Mail::Adapters::MailgunAdapter.new.parse_request(form_request(mailgun_params))

      imap = Escalated::Mail::Adapters::ImapAdapter.new.send(
        :authentication,
        "Authentication-Results: mx.receiver.test;\r\n\tdmarc=fail header.from=example.com\r\n" \
        "Authentication-Results: #{forged}\r\nSubject: x\r\n"
      )

      expect([postmark.authentication, mailgun.authentication, imap])
        .to all(include(dmarc: 'fail', authserv_id: 'mx.receiver.test'))
    end

    it 'reports missing SES verdicts independently of the header trust list' do
      message = { 'mail' => { 'source' => 'dana@example.com' }, 'receipt' => {} }
      parsed = Escalated::Mail::Adapters::SesAdapter.new.parse_request(
        json_request('Type' => 'Notification', 'Message' => message.to_json)
      )

      expect(described_class.evaluate(parsed.authentication, 'example.com', ['mx.example.com']))
        .to eq(described_class::RESULT_NOT_CONFIGURED)
    end

    it 'reads SES verdicts from a notification and ignores headers inside the message' do
      message = {
        'mail' => {
          'source' => 'dana@example.com',
          'destination' => ['support@d.test'],
          'headers' => [{ 'name' => 'Authentication-Results', 'value' => forged },
                        { 'name' => 'Subject', 'value' => 'x' }],
          'commonHeaders' => { 'from' => ['dana@example.com'], 'to' => ['support@d.test'], 'subject' => 'x' }
        },
        'receipt' => { 'spfVerdict' => { 'status' => 'PASS' }, 'dkimVerdict' => { 'status' => 'FAIL' },
                       'dmarcVerdict' => { 'status' => 'FAIL' } }
      }

      parsed = Escalated::Mail::Adapters::SesAdapter.new.parse_request(
        json_request('Type' => 'Notification', 'Message' => message.to_json)
      )

      expect(parsed.authentication).to include(source: 'ses', dmarc: 'fail', dkim: 'fail', spf: 'pass')
    end
  end
end
