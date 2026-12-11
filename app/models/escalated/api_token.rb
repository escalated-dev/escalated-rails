# frozen_string_literal: true

module Escalated
  class ApiToken < ApplicationRecord
    include Escalated::HidesSecrets

    self.table_name = Escalated.table_name('api_tokens')

    # The token hash is only for lookups; never serialized.
    hides_secrets :token

    # Carried here rather than as a column default: MySQL forbids a default on a
    # JSON column, so a database default made the engine impossible to install
    # there at all. Every adapter honours this one the same way.
    attribute :abilities, default: -> { ['*'] }

    belongs_to :tokenable, polymorphic: true

    validates :name, presence: true, length: { maximum: 255 }
    validates :token, presence: true, uniqueness: true, length: { maximum: 64 }

    scope :active, lambda {
      where(expires_at: nil).or(where('expires_at > ?', Time.current))
    }
    scope :expired, lambda {
      where.not(expires_at: nil).where(expires_at: ..Time.current)
    }

    # Create a new API token for a user. `kind` marks what the token is for:
    # nil for staff API tokens, 'mcp' for tokens that work only on the MCP
    # endpoint (docs/mcp.md).
    # Returns { token: <ApiToken>, plain_text_token: <String> }
    def self.create_token(user, name, abilities = ['*'], expires_at = nil, kind: nil)
      plain_text = SecureRandom.hex(32)

      attributes = {
        tokenable_type: user.class.name,
        tokenable_id: user.id,
        name: name,
        token: Digest::SHA256.hexdigest(plain_text),
        abilities: abilities,
        expires_at: expires_at
      }
      attributes[:kind] = kind if kind
      token = create!(attributes)

      { token: token, plain_text_token: plain_text }
    end

    # Look up a token by its plain-text value (hashes before query).
    def self.find_by_plain_text(plain_text)
      return nil if plain_text.blank?

      where(token: Digest::SHA256.hexdigest(plain_text)).first
    end

    # Check whether this token grants the given ability.
    # A token with ["*"] has all abilities.
    def has_ability?(ability)
      abilities_list = abilities || []
      abilities_list.include?('*') || abilities_list.include?(ability.to_s)
    end

    # Whether the token was made on the "Connect an AI assistant" page.
    def mcp?
      has_attribute?(:kind) && self[:kind] == Escalated::Mcp::Settings::TOKEN_KIND
    end

    # Whether this token has passed its expiration date.
    def expired?
      return false if expires_at.nil?

      expires_at <= Time.current
    end
  end
end
