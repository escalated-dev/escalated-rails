# frozen_string_literal: true

require 'rails_helper'

# Cutting quoted history from emailed replies. The fixtures are real Gmail,
# Outlook and Apple Mail bodies, with their CRLF line endings kept
# (.gitattributes).
RSpec.describe Escalated::Mail::QuotedReply do
  def fixture(name)
    File.read(File.expand_path("../../../fixtures/email_replies/#{name}", __dir__), mode: 'rb')
        .force_encoding('UTF-8')
  end

  {
    'Gmail, attribution wrapped over two lines' =>
      ['gmail.txt', "I've reset the printer queue. Can you try again and let me know?\n\nDana"],
    'Apple Mail on iOS, quoted attribution' => ['apple-ios.txt', "Thanks, that fixed it.\n\nSent from my iPhone"],
    'Apple Mail on macOS' => ['apple-macos.txt', "Will do, I'll send the label today."],
    'Outlook, From/Sent block under a rule' =>
      ['outlook.txt', "Hi Sam,\n\nThe replacement ships Monday.\n\nRegards,\nDana Agent"],
    'Outlook, Original Message line' => ['outlook-original-message.txt', 'Approved, go ahead with the refund.']
  }.each do |name, (file, expected)|
    it "keeps only the new text of a plain-text reply (#{name})" do
      expect(described_class.strip_text(fixture(file))).to eq(expected)
    end
  end

  it 'reads the CRLF fixtures with their CRLF line endings' do
    expect(fixture('gmail.txt')).to include("\r\n")
  end

  it 'cuts at the marker line alone' do
    expect(described_class.strip_text("Sounds good.\n\n##- Reply above this line -##\nOld text")).to eq('Sounds good.')
    expect(described_class.strip_text("Ja.\n> ##- Oberhalb dieser Zeile antworten -##\n> Alt")).to eq('Ja.')
  end

  it 'leaves a body without quoted history unchanged' do
    body = "Line one\n\nOn second thought, keep it open.\nThanks"

    expect(described_class.strip_text(body)).to eq(body)
  end

  it 'keeps the whole body when nothing is above the quote, unless told not to' do
    body = "On Tue, Dec 9, 2026 at 10:15 AM Acme <a@b.c> wrote:\n> old\n\nMy answer below the quote."

    expect(described_class.strip_text(body)).to eq(body)
    expect(described_class.strip_text(body, keep_whole_if_empty: false)).to eq('')
  end

  {
    'Gmail' => ['gmail.html', ['<b>Can you try again</b>', 'Dana'],
                ['gmail_quote', 'wrote:', 'Reply above this line', 'still smoking']],
    'Outlook' => ['outlook.html', ['<i>Monday</i>', 'Dana'],
                  ['From:', 'divRplyFwdMsg', 'Reply above this line', 'ESC-00042']],
    'Apple Mail' => ['apple.html', ['<u>fixed</u>', 'Sent from my iPhone'],
                     ['wrote:', 'blockquote', 'Reply above this line']]
  }.each do |name, (file, kept, removed)|
    it "keeps the formatting above the cut in an HTML reply (#{name})" do
      html = described_class.strip_html(fixture(file))

      kept.each { |fragment| expect(html).to include(fragment) }
      removed.each { |fragment| expect(html).not_to include(fragment) }
    end
  end

  it 'writes the marker line in the current locale' do
    expect(described_class.marker_line).to eq('##- Reply above this line -##')
    I18n.with_locale(:de) do
      expect(described_class.marker_line).to eq('##- Oberhalb dieser Zeile antworten -##')
    end
  end
end
