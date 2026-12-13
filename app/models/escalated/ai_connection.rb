# frozen_string_literal: true

module Escalated
  # An AI assist provider connection (docs/ai-assist.md).
  #
  # `api_key` is sealed at rest (Escalated::Support::SealedValue) and kept out
  # of serialization; the admin page learns only whether one is set.
  class AiConnection < ApplicationRecord
    include Escalated::HidesSecrets

    self.table_name = Escalated.table_name('ai_connections')

    DRIVER_OPENAI_COMPATIBLE = 'openai_compatible'
    DRIVER_ANTHROPIC = 'anthropic'
    DRIVERS = [DRIVER_OPENAI_COMPATIBLE, DRIVER_ANTHROPIC].freeze

    hides_secrets :api_key

    scope :active, -> { where(is_active: true) }

    def api_key
      Escalated::Support::SealedValue.open(self[:api_key])
    end

    def api_key=(value)
      self[:api_key] = value.nil? || value.to_s.empty? ? nil : Escalated::Support::SealedValue.seal(value)
    end

    def api_key?
      self[:api_key].present?
    end

    # The shape the admin page receives. Never includes the key.
    def to_admin_hash
      {
        id: id,
        name: name,
        driver: driver,
        base_url: base_url,
        model: model,
        is_active: is_active ? true : false,
        api_key_set: api_key?
      }
    end
  end
end
