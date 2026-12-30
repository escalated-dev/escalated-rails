# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Escalated::Mail::AddressParser do
  {
    'jane@example.com' => ['', 'jane@example.com'],
    '"Doe, Jane" <jane@example.com>' => ['Doe, Jane', 'jane@example.com'],
    '"Jane \"JD\" Doe" <jane@example.com>' => ['Jane "JD" Doe', 'jane@example.com'],
    'Doe, Jane <jane@example.com>' => ['Doe, Jane', 'jane@example.com'],
    "Jane\r\n Doe\r\n\t<jane@example.com>" => ['Jane Doe', 'jane@example.com'],
    'Jürgen Müller <j@example.com>' => ['Jürgen Müller', 'j@example.com'],
    '"<other@example.org>" <jane@example.com>' => ['<other@example.org>', 'jane@example.com'],
    '(<other@example.org>) jane@example.com' => ['', 'jane@example.com'],
    'Jane (a (b) <other@example.org>) <jane@example.com>' => ['Jane', 'jane@example.com'],
    'Jane :( <jane@example.com>' => ['Jane :(', 'jane@example.com'],
    'Jane "JD <jane@example.com>' => ['Jane "JD', 'jane@example.com'],
    'Jane @ Acme <jane@example.com>' => ['Jane @ Acme', 'jane@example.com'],
    'jane@example.com, ' => ['', 'jane@example.com'],
    'Team: jane@example.com;' => ['', 'jane@example.com'],
    'Jane <jane@example.com (Work)>' => ['Jane', 'jane@example.com'],
    "Jane < jane\r\n @ example.com >" => ['Jane', 'jane@example.com'],
    '<"j @ d" @example.com>' => ['', '"j @ d"@example.com'],
    'Alice <alice(work)@example.com>' => ['Alice', 'alice@example.com'],
    'alice (work) @(x)example.(y)com' => ['', 'alice@example.com'],
    '<"a.(x)"@example.com>' => ['', '"a.(x)"@example.com'],
    'Pat <pat@example.com (A > B)>' => ['Pat', 'pat@example.com'],
    'Pat <pat@example.com (6" display)>' => ['Pat', 'pat@example.com'],
    'Jane <"j(d)"@example.com (b@example.org)>' => ['Jane', '"j(d)"@example.com'],
    '"<other@example.org>"@example.com' => ['', '"<other@example.org>"@example.com']
  }.each do |header, sender|
    it "reads the one sender of #{header.inspect}" do
      expect(described_class.sender(header)).to eq(sender)
    end
  end

  [
    'a@example.com, b@example.org',
    'a@example.org, <b@example.com>',
    'A <a@example.com>, B <b@example.org>',
    '<a@example.com> <b@example.org>',
    '<a@example.com> b@example.org',
    'a@example.com, b @ example.org',
    'a@example.com (x, b@example.org',
    'a@example.com, B <b@example.org',
    'Team: a@example.com, b@example.org;',
    'b@example.org: a@example.com',
    'Jane <a@example.com (Work) b@example.org>',
    'Jane <a(x)b@example.com>',
    'a(x)b@example.com',
    'a@example.com(x)b@example.org',
    'Jane <a@example.com (Work>',
    'Jane Doe',
    'a@example.com b@example.org'
  ].each do |header|
    it "names no sender for #{header.inspect}" do
      expect(described_class.sender(header)).to eq([header, ''])
    end
  end

  it 'takes the first address of a recipient list' do
    list = '"Support, EU" <support@example.com>; x@example.com'
    expect(described_class.first_email(list)).to eq('support@example.com')
    expect(described_class.first_email('')).to eq('')
  end

  it 'reads a very long header quickly' do
    headers = ['<' * 200_000, '(' * 200_000, '"' * 200_001, 'a@b,' * 50_000, "<\"#{'\\' * 200_000}",
               '<(>' * 70_000, "a#{' ' * 200_000}b@c", '(a)' * 70_000, "é#{'x' * 200_000}<"]

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    headers.each { |header| described_class.sender(header) }
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 10
  end
end
