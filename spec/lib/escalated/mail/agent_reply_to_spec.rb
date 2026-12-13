# frozen_string_literal: true

require 'rails_helper'

# The agent Reply-To (agent reply by email): reply+{ticket}.a{user}.{mac16}@domain.
RSpec.describe Escalated::Mail::MessageIdUtil do
  let(:secret) { 'secret' }

  def mac_of(address)
    address.split('@').first[-16..]
  end

  it 'builds an agent Reply-To bound to the ticket and the user' do
    address = described_class.build_agent_reply_to(42, 7, secret, 'support.example.com')
    expected_mac = OpenSSL::HMAC.hexdigest('SHA256', secret, '42|7|agent')[0, 16]

    expect(address).to eq("reply+42.a7.#{expected_mac}@support.example.com")
    expect(described_class.verify_agent_reply_to(address, secret)).to eq([42, '7'])
    expect(described_class.agent_reply_to?(address)).to be(true)
  end

  it 'accepts UUID and ULID user ids and keeps their spelling' do
    %w[9b2f3c1e-2d4a-4b8e-9f00-1a2b3c4d5e6f 01HZX3M4N5P6Q7R8S9T0VWXYZA].each do |user_id|
      address = described_class.build_agent_reply_to(5, user_id, secret, 'd.test')

      expect(described_class.verify_agent_reply_to(address, secret)).to eq([5, user_id])
    end
  end

  it 'refuses a user id that cannot be written into an address' do
    expect(described_class.build_agent_reply_to(5, 'a.b@c', secret, 'd.test')).to be_nil
  end

  it 'rejects a tampered or re-pointed agent Reply-To' do
    address = described_class.build_agent_reply_to(42, 7, secret, 'd.test')
    mac = mac_of(address)

    expect(described_class.verify_agent_reply_to("reply+42.a8.#{mac}@d.test", secret)).to be_nil
    expect(described_class.verify_agent_reply_to("reply+43.a7.#{mac}@d.test", secret)).to be_nil
    expect(described_class.verify_agent_reply_to('reply+42.a7.0000000000000000@d.test', secret)).to be_nil
    expect(described_class.verify_agent_reply_to(address, 'other-secret')).to be_nil
    expect(described_class.verify_agent_reply_to(address, '')).to be_nil
    # Shortened MACs are not accepted.
    expect(described_class.verify_agent_reply_to("reply+42.a7.#{mac[0, 8]}@d.test", secret)).to be_nil
  end

  it 'accepts an upper-cased MAC, as some servers change case' do
    address = described_class.build_agent_reply_to(42, 7, secret, 'd.test')

    expect(described_class.verify_agent_reply_to(address.upcase, secret)).to eq([42, '7'])
  end

  it 'keeps the requester format and the agent format apart' do
    requester = described_class.build_reply_to(42, secret, 'd.test')
    agent = described_class.build_agent_reply_to(42, 7, secret, 'd.test')

    expect(described_class.agent_reply_to?(requester)).to be(false)
    expect(described_class.verify_agent_reply_to(requester, secret)).to be_nil
    expect(described_class.verify_reply_to(agent, secret)).to be_nil
    expect(described_class.verify_reply_to(requester, secret)).to eq(42)
  end
end
