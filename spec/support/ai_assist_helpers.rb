# frozen_string_literal: true

require 'json'
require 'webmock'
require 'webmock/rspec/matchers'

# Shared setup for the AI assist specs (docs/ai-assist.md). Provider calls
# are stubbed with WebMock; `ai_requests` holds what was sent, oldest first.
# Tag a group `:ai_assist` to use it.
module AiAssistHelpers
  include WebMock::API
  include WebMock::Matchers

  AI_TEST_KEY = 'sk-test-9f8e7d6c5b4a3210'

  def ai_connection(attributes = {})
    attributes = attributes.dup
    key = attributes.key?(:api_key) ? attributes.delete(:api_key) : AI_TEST_KEY
    connection = Escalated::AiConnection.new({
      name: 'OpenAI', driver: 'openai_compatible', base_url: 'https://api.openai.com/v1',
      model: 'gpt-test', is_active: true
    }.merge(attributes))
    connection.api_key = key.to_s.empty? ? nil : key
    connection.save!
    connection
  end

  def ai_enable(settings = {})
    Escalated::Ai::Settings.save({ 'ai_enabled' => true }.merge(settings.transform_keys(&:to_s)))
  end

  def json_answer(body, status: 200)
    { status: status, headers: { 'Content-Type' => 'application/json' }, body: JSON.generate(body) }
  end

  def openai_answer(text = 'Hello from the model')
    json_answer({
                  model: 'gpt-test-2026',
                  choices: [{ message: { role: 'assistant', content: text }, finish_reason: 'stop' }],
                  usage: { prompt_tokens: 120, completion_tokens: 30 }
                })
  end

  # Answer every provider request with +answers+ in turn (the last repeats),
  # recording each request in `ai_requests`.
  def stub_provider(*answers, url: /.*/)
    answers = [openai_answer] if answers.empty?
    stub_request(:any, url).to_return do |request|
      ai_requests << request
      answers[[ai_requests.length - 1, answers.length - 1].min]
    end
  end

  def stub_openai(text = 'Hello from the model')
    stub_provider(openai_answer(text))
  end

  def ai_requests
    @ai_requests ||= []
  end

  def ai_last_body
    raise 'nothing was sent to the provider' if ai_requests.empty?

    JSON.parse(ai_requests.last.body)
  end

  def ai_bodies
    ai_requests.map { |request| request.body.to_s.empty? ? {} : JSON.parse(request.body) }
  end
end

RSpec.configure do |config|
  config.include AiAssistHelpers, :ai_assist
  config.before(:each, :ai_assist) do
    WebMock.enable!
    WebMock.disable_net_connect!
    # Rate limits and the temperature memory live in Rails.cache.
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
  end
  config.after(:each, :ai_assist) do
    WebMock.reset!
    WebMock.allow_net_connect!
    WebMock.disable!
  end
end
