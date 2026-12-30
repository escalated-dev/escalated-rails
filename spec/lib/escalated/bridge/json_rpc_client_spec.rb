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

  it 'tells a closed pipe from a timeout' do
    sent, host = IO.pipe
    answers, runtime = IO.pipe
    runtime.close

    expect { described_class.new(host, answers).call('endpoint', {}, 5, nil) }.to raise_error(/connection lost/)
  ensure
    [sent, host, answers].each(&:close)
  end

  it 'times out on an unfinished line and reads the rest of it later' do
    sent, host = IO.pipe
    answers, runtime = IO.pipe
    client = described_class.new(host, answers)
    late = { jsonrpc: '2.0', id: 1, result: 'late' }.to_json
    runtime.write(late[0, 10])

    expect { Timeout.timeout(5) { client.call('endpoint', {}, 0.05, nil) } }.to raise_error(/JSON-RPC timeout/)
    runtime.puts(late[10..])
    runtime.puts({ jsonrpc: '2.0', id: 2, result: 'für mich' }.to_json)

    expect(client.call('endpoint', {}, 5, nil)).to eq('für mich')
  ensure
    [sent, host, answers, runtime].each(&:close)
  end

  it 'stops at the deadline while an unfinished line keeps coming' do
    sent, host = IO.pipe
    answers = instance_double(IO, wait_readable: true)
    allow(answers).to receive(:readpartial) { +'x' }

    expect { Timeout.timeout(5) { described_class.new(host, answers).call('endpoint', {}, 0.05, nil) } }
      .to raise_error(/JSON-RPC timeout/)
  ensure
    [sent, host].each(&:close)
  end

  it 'refuses a finished line over the size limit, but not what follows it' do
    stub_const("#{described_class}::MAX_MESSAGE_SIZE", 10)
    answers, runtime = IO.pipe
    client = described_class.new(nil, answers)
    runtime.write("#{'x' * 11}\nshort\n")

    expect { client.read_line(5) }.to raise_error(/maximum size/)
    expect(client.read_line(5)).to eq('short')
  ensure
    [answers, runtime].each(&:close)
  end

  it 'gives up a write that the runtime does not take, and closes its stdin' do
    sent, host = IO.pipe
    answers, runtime = IO.pipe
    client = described_class.new(host, answers)

    expect { Timeout.timeout(5) { client.call('endpoint', { body: 'x' * 1_000_000 }, 0.1, nil) } }
      .to raise_error(/JSON-RPC timeout writing/)
    expect(host).to be_closed
  ensure
    [sent, host, answers, runtime].each(&:close)
  end

  it 'serves a callback of an outer call in its own context while a nested call waits' do
    sent, host = IO.pipe
    answers, runtime = IO.pipe
    client = described_class.new(host, answers)
    served = []
    inner = ->(method, _params) { served << [:inner, method] }
    outer = lambda do |method, _params|
      served << [:outer, method]
      client.call('action', {}, 5, inner) if method == 'ctx.emit'
    end
    [{ id: 5, method: 'ctx.emit', params: { host_call_id: 1 } },
     { id: 6, method: 'ctx.tags.all', params: { host_call_id: 1 } },
     { id: 7, method: 'ctx.tags.all', params: { host_call_id: 2 } },
     { id: 2, result: 'inner' }, { id: 1, result: 'outer' }].each do |message|
      runtime.puts({ jsonrpc: '2.0', **message }.to_json)
    end

    expect(client.call('badge', {}, 5, outer)).to eq('outer')
    expect(served).to eq([[:outer, 'ctx.emit'], [:outer, 'ctx.tags.all'], [:inner, 'ctx.tags.all']])
  ensure
    [sent, host, answers, runtime].each(&:close)
  end
end
