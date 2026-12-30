# frozen_string_literal: true

require 'json'
require 'active_support/message_encryptor'

module Escalated
  module Support
    # Finishes a SAML sign-in only in the browser that started it.
    #
    # The identity provider answers with a cross-site POST, which carries no
    # SameSite=Lax cookie. So the ACS checks the answer and seals the identity
    # into a link, and the page behind that link, a GET with the cookies, signs
    # in only if this browser started the request the answer is for.
    module SsoHandoff
      # Seconds the sealed link works.
      LINK_TTL = 120
      COOKIE_PREFIX = 'escalated_sso_'
      # Sign-ins one browser may have open, each with a cookie of its own.
      MAX_PENDING = 5

      module_function

      # Note that this browser started the request with this ID.
      def start(cookies, request_id, secure:)
        pending = cookies.to_h.select { |name, _| name.start_with?(COOKIE_PREFIX) }
        pending = pending.sort_by { |_, value| value.to_i }.map(&:first)
        pending.first([pending.size - MAX_PENDING + 1, 0].max).each { |name| cookies.delete(name) }

        cookies[cookie_name(request_id)] = {
          value: Time.now.to_i.to_s, httponly: true, secure: secure, same_site: :lax,
          expires: (Escalated::Services::SsoService::SAML_REQUEST_TTL + LINK_TTL).seconds.from_now
        }
      end

      def seal(request_id, identity)
        encryptor.encrypt_and_sign({ id: request_id, identity: identity }.to_json, expires_in: LINK_TTL.seconds)
      end

      # The identity in a sealed link, once, in the browser that started the
      # sign-in.
      def open(cookies, sealed)
        data = JSON.parse(encryptor.decrypt_and_verify(sealed) || 'null')
        refuse('the sign-in link has expired') if data.nil?
        name = cookie_name(data['id'])
        refuse('this browser did not start the sign-in') if cookies[name].blank?

        cookies.delete(name)
        used = !Escalated::SsoMessageId.claim('saml_handoff', data['id'], Time.now.to_i + LINK_TTL)
        refuse('the sign-in link was already used') if used

        data['identity'].symbolize_keys
      rescue ActiveSupport::MessageEncryptor::InvalidMessage
        refuse('the sign-in link is not valid or has expired')
      end

      def cookie_name(request_id)
        COOKIE_PREFIX + Digest::SHA256.hexdigest(request_id.to_s).first(32)
      end

      def refuse(reason)
        raise Escalated::Services::SsoValidationError, "SSO refused: #{reason}."
      end

      def encryptor
        key = Rails.application.key_generator.generate_key('escalated sso handoff', 32)
        ActiveSupport::MessageEncryptor.new(key, cipher: 'aes-256-gcm', url_safe: true)
      end

      private_class_method :cookie_name, :refuse, :encryptor
    end
  end
end
