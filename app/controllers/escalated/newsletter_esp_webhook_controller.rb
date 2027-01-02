# frozen_string_literal: true

module Escalated
  class NewsletterEspWebhookController < ActionController::API
    include Escalated::NewsletterAccess

    # Why SendGrid drops a mail because of its address. The other reasons are
    # about the message or the account: an invalid SMTPAPI header, spam
    # content, a recipient list over the package quota.
    SENDGRID_ADDRESS_DROPS = ['bounced address', 'invalid', 'unsubscribed address', 'spam reporting address'].freeze

    before_action :ensure_newsletters_enabled!

    def postmark
      token = token_from_message_id(params[:MessageID].to_s)
      case params[:RecordType].to_s
      when 'Open'
        tracker.record_open(token)
      when 'Click'
        tracker.record_click(token, params[:OriginalLink].to_s)
      when 'Bounce'
        tracker.record_bounce(token, postmark_hard_bounce?(params[:Type].to_s) ? 'hard' : 'soft',
                              params[:Description].to_s)
      when 'SpamComplaint'
        tracker.record_complaint(token)
      end

      render json: { ok: true }
    end

    def mailgun
      data = object(object(payload)['event-data'])
      event = data['event'].to_s
      token = token_from_message_id(object(object(data['message'])['headers'])['message-id'].to_s)
      case event
      when 'opened'
        tracker.record_open(token)
      when 'clicked'
        tracker.record_click(token, data['url'].to_s)
      when 'failed'
        type = data['severity'] == 'permanent' ? 'hard' : 'soft'
        tracker.record_bounce(token, type, object(data['delivery-status'])['description'].to_s)
      when 'complained'
        tracker.record_complaint(token)
      end

      render json: { ok: true }
    end

    def ses
      envelope = object(payload)
      body = envelope['Message']
      body = parse_json(body) if body.is_a?(String)
      body = envelope unless body.is_a?(Hash)
      token = ses_token(object(body['mail']))
      # Event publishing sends eventType, the feedback of an identity notificationType.
      case body['eventType'] || body['notificationType']
      when 'Open'
        tracker.record_open(token)
      when 'Click'
        tracker.record_click(token, object(body['click'])['link'].to_s)
      when 'Bounce'
        bounce = object(body['bounce'])
        type = bounce['bounceType'] == 'Permanent' ? 'hard' : 'soft'
        tracker.record_bounce(token, type, bounce['bounceSubType'].to_s)
      when 'Complaint'
        tracker.record_complaint(token)
      end

      render json: { ok: true }
    end

    def sendgrid
      events = payload.is_a?(Array) ? payload.grep(Hash) : []
      events.each do |event|
        token = token_from_message_id((event['smtp-id'] || event['sg_message_id']).to_s)
        case event['event']
        when 'open'
          tracker.record_open(token)
        when 'click'
          tracker.record_click(token, event['url'].to_s)
        when 'bounce'
          # The other type, blocked, is a temporary refusal.
          tracker.record_bounce(token, event['type'] == 'bounce' ? 'hard' : 'soft', event['reason'].to_s)
        when 'dropped'
          reason = event['reason'].to_s
          permanent = SENDGRID_ADDRESS_DROPS.include?(reason.strip.downcase)
          tracker.record_bounce(token, permanent ? 'hard' : 'soft', reason)
        when 'spamreport'
          tracker.record_complaint(token)
        end
      end

      render json: { ok: true }
    end

    private

    # The posted JSON whatever its content type (Amazon posts text/plain), or
    # the fields of a form.
    def payload
      @payload ||= parse_json(request.raw_post) || request.request_parameters
    end

    def parse_json(text)
      JSON.parse(text)
    rescue JSON::ParserError, EncodingError
      nil
    end

    def object(value)
      value.is_a?(Hash) ? value : {}
    end

    def tracker
      @tracker ||= Escalated::Newsletter::Tracker.new
    end

    def postmark_hard_bounce?(type)
      %w[HardBounce BadEmailAddress BlockedRecipient].include?(type)
    end

    # Amazon gives each mail a messageId of its own. The one it was sent with
    # is among the original headers.
    def ses_token(mail)
      headers = Array(mail['headers']).grep(Hash).select { |header| header['name'].to_s.casecmp?('message-id') }
      ids = headers.pluck('value') + [object(mail['commonHeaders'])['messageId'], mail['messageId']]
      ids.map { |id| token_from_message_id(id.to_s) }.find(&:present?).to_s
    end

    def token_from_message_id(message_id)
      return Regexp.last_match(1) if message_id.match(/n-\d+-([A-Za-z0-9]+)@/)

      local_part = message_id.split('@').first.to_s
      return Regexp.last_match(1) if local_part.match(/^n-\d+-([A-Za-z0-9]+)$/)

      ''
    end
  end
end
