# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::Bridge::JsonRpcClient do
  it 'does not take what a timed-out call still sends for the next call' do
    sent, host = IO.pipe
    answers, runtime = IO.pipe
    client = described_class.new(host, answers)
    served = []
    handler = ->(method, _params) { served << method }

    expect { client.call('endpoint', {}, 0.05, handler) }.to raise_error(/timeout/)
    runtime.puts({ jsonrpc: '2.0', id: 1, result: 'late' }.to_json)
    runtime.puts({ jsonrpc: '2.0', id: 7, method: 'ctx.tickets.create', params: { host_call_id: 1 } }.to_json)
    runtime.puts({ jsonrpc: '2.0', id: 8, method: 'ctx.tags.all', params: { host_call_id: 2 } }.to_json)
    runtime.puts({ jsonrpc: '2.0', id: 2, result: 'mine' }.to_json)

    expect(client.call('endpoint', {}, 5, handler)).to eq('mine')
    expect(served).to eq(['ctx.tags.all'])
  ensure
    [sent, host, answers, runtime].each(&:close)
  end
end
