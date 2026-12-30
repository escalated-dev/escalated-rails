# frozen_string_literal: true

require 'rails_helper'

# The bridge's `cron` and `badge` calls (domain-model/plugin-contract.md).
RSpec.describe Escalated::Bridge::PluginBridge do
  # Stands in for the runtime's JSON-RPC client: records each call and lets
  # the test answer it, calling back into ctx.* like a plugin would.
  let(:rpc_class) do
    Class.new do
      attr_reader :calls

      def initialize(&answer)
        @calls = []
        @answer = answer
      end

      def call(method, params, timeout, handler)
        @calls << [method, params, timeout]
        @answer.call(method, params, handler)
      end
    end
  end

  let(:bridge) { described_class.new }
  let(:user) { create(:user, :agent, name: 'Viewer Vee') }

  def runtime(&answer)
    rpc = rpc_class.new(&answer)
    bridge.instance_variable_set(:@rpc, rpc)
    allow(bridge).to receive(:ensure_alive).and_return(true)
    activate_sdk_plugins('@acme/crm')
    rpc
  end

  def current_user_outside_a_call
    bridge.instance_variable_get(:@context_handler).call('ctx.currentUser', {})
  end

  it 'asks a badge as the viewer within the filter timeout' do
    rpc = runtime { |_m, _p, handler| "for #{handler.call('ctx.currentUser', {})&.fetch('id')}" }

    expect(bridge.badge('@acme/crm', 'Inbox', user: user)).to eq("for #{user.id}")
    expect(rpc.calls).to eq([['badge', { 'plugin' => '@acme/crm', 'component' => 'Inbox' }, 5]])
    expect(current_user_outside_a_call).to be_nil
  end

  it 'answers numbers and strings, and nil for anything else or a failure' do
    runtime { 7 }
    expect(bridge.badge('@acme/crm', 'Count', user: user)).to eq(7)
    runtime { { 'n' => 1 } }
    expect(bridge.badge('@acme/crm', 'Count', user: user)).to be_nil
    runtime { raise 'badge failed' }
    expect(bridge.badge('@acme/crm', 'Count', user: user)).to be_nil
    expect(current_user_outside_a_call).to be_nil
  end

  it 'runs a cron schedule as no user within the action timeout, logging a failure' do
    seen = []
    rpc = runtime { |_m, _p, handler| seen << handler.call('ctx.currentUser', {}) }
    expect(bridge.cron('@acme/crm', '* * * * *')).to be(true)
    expect(rpc.calls).to eq([['cron', { 'plugin' => '@acme/crm', 'schedule' => '* * * * *' }, 30]])
    expect(seen).to eq([nil])

    runtime { raise 'cron failed' }
    expect(bridge.cron('@acme/crm', '* * * * *')).to be(false)
  end

  it 'serves simultaneous calls one after another, each as its own user' do
    other = create(:user, :agent)
    runtime do |_m, _p, handler|
      before = handler.call('ctx.currentUser', {})['id']
      sleep 0.05
      "#{before} #{handler.call('ctx.currentUser', {})['id']}"
    end
    allow(Escalated::Bridge::SdkPluginActivation).to receive(:active?).and_return(true)

    answers = [user, other].map { |viewer| Thread.new { bridge.badge('@acme/crm', 'Inbox', user: viewer) } }
                           .map(&:value)

    expect(answers).to eq(["#{user.id} #{user.id}", "#{other.id} #{other.id}"])
  end

  it 'serves a call nested in another and then goes on as the first user' do
    other = create(:user, :agent)
    runtime do |_m, params, handler|
      inner = bridge.badge('@acme/crm', 'Inner', user: other) if params['component'] == 'Outer'
      [inner, handler.call('ctx.currentUser', {})['id']].compact.join(' ')
    end

    expect(bridge.badge('@acme/crm', 'Outer', user: user)).to eq("#{other.id} #{user.id}")
  end

  it 'counts the actions that wait for the lock against the queue depth' do
    stub_const("#{described_class}::MAX_QUEUE_DEPTH", 1)
    allow(Escalated::Bridge::SdkPluginActivation).to receive(:active_names).and_return(['@acme/crm'])
    started = Queue.new
    finish = Queue.new
    rpc = runtime do
      started << true
      finish.pop
    end
    slow = Thread.new { bridge.dispatch_action('first', {}) }
    started.pop

    dropped = Thread.new { bridge.dispatch_action('second', {}) }.join(5)
    finish << true
    slow.join

    expect(dropped).not_to be_nil
    finish << true
    bridge.dispatch_action('third', {})
    expect(rpc.calls.map { |_method, params, _timeout| params['hook'] }).to eq(%w[first third])
  end

  it 'drops a runtime that no longer reads' do
    sent, stdin = IO.pipe
    bridge.instance_variable_set(:@stdin, stdin)
    runtime do
      stdin.close
      raise 'JSON-RPC timeout writing to the plugin runtime'
    end

    expect(bridge.badge('@acme/crm', 'Count', user: user)).to be_nil
    expect(bridge.instance_variable_get(:@rpc)).to be_nil
  ensure
    sent.close
  end

  it 'starts the file the runtime package ships' do
    allow(bridge).to receive(:runtime_available?).and_return(true)
    allow(Open3).to receive(:popen3).and_raise(Errno::ENOENT)

    bridge.boot

    expect(Open3).to have_received(:popen3)
      .with('node node_modules/@escalated-dev/plugin-runtime/build/bin/escalated-plugins.js', chdir: Rails.root.to_s)
  end
end
