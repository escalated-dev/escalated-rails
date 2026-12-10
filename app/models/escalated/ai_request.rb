# frozen_string_literal: true

module Escalated
  # One AI assist request, for the admin usage table (docs/ai-assist.md).
  # `prompt` and `response` are filled only while `ai_log_content` is on, and
  # are stored sealed (Escalated::Support::SealedValue).
  class AiRequest < ApplicationRecord
    include Escalated::HidesSecrets

    self.table_name = Escalated.table_name('ai_requests')

    STATUS_SUCCESS = 'success'
    STATUS_ERROR = 'error'

    hides_secrets :prompt, :response

    belongs_to :ai_connection, class_name: 'Escalated::AiConnection', optional: true

    def prompt
      Escalated::Support::SealedValue.open(self[:prompt])
    end

    def prompt=(value)
      self[:prompt] = value.nil? ? nil : Escalated::Support::SealedValue.seal(value)
    end

    def response
      Escalated::Support::SealedValue.open(self[:response])
    end

    def response=(value)
      self[:response] = value.nil? ? nil : Escalated::Support::SealedValue.seal(value)
    end
  end
end
