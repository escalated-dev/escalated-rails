# frozen_string_literal: true

module Escalated
  # One minute to exchange a freshly approved code. Only its digest is stored.
  class ExtensionCode < ApplicationRecord
    self.table_name = Escalated.table_name('extension_codes')

    KIND = 'browser_extension'

    def self.issue(user, consent, extension_id)
      where(expires_at: ...Time.current).delete_all
      code = SecureRandom.urlsafe_base64(32)
      create!(digest: Digest::SHA256.hexdigest(code), user_id: user.id, client_name: consent[:client_name],
              challenge: consent[:code_challenge], redirect_uri: consent[:redirect_uri],
              extension_id: extension_id, expires_at: 60.seconds.from_now)
      code
    end

    def self.exchange(code, verifier, redirect_uri, &staff)
      transaction do
        # Serialize redemption before checking the verifier, including on SQLite.
        rows = where(digest: Digest::SHA256.hexdigest(code))
        claimed = rows.where(used: false).update_all(used: true)
        row = rows.first
        next unless row

        if claimed.zero?
          ApiToken.where(id: row.issued_token_id, kind: KIND).destroy_all if row.issued_token_id
          next
        end

        row.redeem(verifier, redirect_uri, &staff)
      end
    end

    def redeem(verifier, uri)
      return if expires_at <= Time.current || uri != redirect_uri
      return unless verifier.match?(/\A[a-zA-Z0-9._~-]{43,128}\z/)

      computed = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
      return unless ActiveSupport::SecurityUtils.secure_compare(challenge, computed)

      user = Escalated.configuration.user_model.find_by(id: user_id)
      return unless user && yield(user)

      name = client_name.empty? ? 'Browser extension' : "Browser extension (#{client_name})"
      days = Escalated.configuration.api_token_expiry_days.to_i
      expiry = days.positive? ? days.days.from_now : nil
      issued = ApiToken.create_token(user, name, ['agent'], expiry, kind: KIND)
      issued[:token].update!(extension_id: extension_id)
      update!(issued_token_id: issued[:token].id)
      { token: issued[:plain_text_token], token_type: 'Bearer', expires_at: expiry&.iso8601,
        user: { id: user.id, email: user.email, name: user.try(:name) || user.email } }
    end
  end
end
