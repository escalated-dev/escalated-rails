# frozen_string_literal: true

module Escalated
  class Newsletter
    # Pulls pending deliveries in batches, dispatches them via ActionMailer,
    # applies retry/backoff, finalizes completed newsletters, and auto-pauses
    # campaigns whose bounce rate exceeds the configured threshold.
    class Dispatcher
      def initialize(renderer: Renderer.new, bounces: BounceSuppressionStore.new)
        @renderer = renderer
        @bounces = bounces
      end

      def dispatch_batch
        return unless Escalated.configuration.enable_newsletters?

        reclaim_stuck_rows

        remaining_capacity = rate_limit_remaining
        return if remaining_capacity <= 0

        batch_size = [Escalated.configuration.newsletter_batch_size, remaining_capacity].min

        claimable.order(:id).limit(batch_size).pluck(:id).each do |id|
          # A long batch may run into the next minute or beside another run.
          break if rate_limit_remaining <= 0

          # Gone when its contact was deleted meanwhile.
          delivery = Escalated::NewsletterDelivery.find_by(id: id) if claim(id)
          dispatch_one(delivery) if delivery
        end

        check_auto_pause_across_active_newsletters
        finalize_completed_newsletters
      end

      def self.rate_counters
        @rate_counters ||= {}
      end

      private

      # Pending, due, and of a newsletter that is being sent: not one paused
      # after too many bounces.
      def claimable
        Escalated::NewsletterDelivery
          .pending
          .where(newsletter_id: Escalated::Newsletter.where(status: 'sending').select(:id))
          .where('next_attempt_at IS NULL OR next_attempt_at <= ?', Time.current)
      end

      # Right before it is mailed, so no other run mails it too and a pause
      # stops the rest of the batch.
      def claim(id)
        claimable.where(id: id).update_all(status: 'queued', claimed_at: Time.current) == 1
      end

      def dispatch_one(delivery)
        delivery_full = Escalated::NewsletterDelivery
                        .includes(:contact, newsletter: :template)
                        .find(delivery.id)
        return suppress(delivery) unless mailable?(delivery_full)

        html = @renderer.render(delivery_full)

        host = URI.parse(Escalated.configuration.app_url || 'http://localhost').host || 'localhost'
        unsub = @renderer.unsubscribe_url(delivery_full)

        mailer.headers(
          'List-Unsubscribe' => "<#{unsub}>",
          'List-Unsubscribe-Post' => 'List-Unsubscribe=One-Click',
          'X-Escalated-Newsletter-Id' => delivery_full.newsletter_id.to_s,
          'Message-ID' => "<n-#{delivery_full.newsletter_id}-#{delivery_full.tracking_token}@#{host}>"
        )

        mailer.mail(
          to: delivery_full.email_at_send,
          from: format_from(delivery_full),
          reply_to: delivery_full.newsletter.reply_to.presence,
          subject: delivery_full.newsletter.subject,
          body: html,
          content_type: 'text/html'
        ).deliver

        delivery.update!(status: 'sent', sent_at: Time.current, claimed_at: nil)
        Escalated::Newsletter.where(id: delivery.newsletter_id).update_all('summary_sent = summary_sent + 1')
        increment_rate_limit_counter
      rescue StandardError => e
        Rails.logger.warn("Newsletter delivery #{delivery.id} failed: #{e.message}")
        attempts = delivery.attempt_count + 1
        if attempts >= 3
          delivery.update!(status: 'failed', failure_reason: e.message,
                           attempt_count: attempts, claimed_at: nil)
        else
          delivery.update!(status: 'pending', attempt_count: attempts, claimed_at: nil,
                           next_attempt_at: backoff_for(attempts).from_now)
        end
      end

      # Who may be mailed can have changed since the newsletter was planned.
      def mailable?(delivery)
        delivery.contact.marketing_opt_out_at.nil? && !@bounces.bounced?(delivery.email_at_send)
      end

      def suppress(delivery)
        delivery.update!(status: 'suppressed', claimed_at: nil)
      end

      def mailer
        @mailer ||= ActionMailer::Base.new
      end

      def format_from(delivery)
        if delivery.newsletter.from_name.present?
          %("#{delivery.newsletter.from_name}" <#{delivery.newsletter.from_email}>)
        else
          delivery.newsletter.from_email
        end
      end

      def reclaim_stuck_rows
        cutoff = Escalated.configuration.newsletter_claim_timeout_minutes.minutes.ago
        Escalated::NewsletterDelivery
          .queued
          .where(claimed_at: ...cutoff)
          .update_all(status: 'pending', claimed_at: nil)
      end

      def finalize_completed_newsletters
        Escalated::Newsletter.where(status: 'sending').find_each do |n|
          remaining = Escalated::NewsletterDelivery.exists?(newsletter_id: n.id, status: %w[pending queued])
          n.update!(status: 'sent', sent_at: n.sent_at || Time.current) unless remaining
        end
      end

      def check_auto_pause_across_active_newsletters
        threshold = Escalated.configuration.newsletter_auto_pause_threshold
        rate = Escalated.configuration.newsletter_auto_pause_bounce_rate
        Escalated::Newsletter.where(status: 'sending').find_each do |n|
          # Not the suppressed: they were never mailed.
          terminal_statuses = %w[sent bounced complained failed]
          first_terminal = Escalated::NewsletterDelivery
                           .where(newsletter_id: n.id, status: terminal_statuses)
                           .order(:id)
                           .limit(threshold)
          total = first_terminal.count
          next unless total >= threshold

          bounced = first_terminal.select { |delivery| delivery.status == 'bounced' }.count
          if total.positive? && bounced.to_f / total >= rate
            n.update!(status: 'paused')
            Rails.logger.warn("Newsletter #{n.id} auto-paused: #{bounced}/#{total} bounced")
          end
        end
      end

      def rate_limit_remaining
        limit = Escalated.configuration.newsletter_rate_limit_per_minute.to_i
        return Float::INFINITY if limit <= 0

        [limit - rate_counter_value, 0].max
      end

      def increment_rate_limit_counter
        self.class.rate_counters[rate_limit_key] = rate_counter_value + 1
        Rails.cache.write(rate_limit_key, self.class.rate_counters[rate_limit_key], expires_in: 70.seconds)
      rescue StandardError => e
        Rails.logger.warn("Newsletter rate counter update failed: #{e.message}")
      end

      def rate_limit_key
        "escalated.newsletters.dispatch.#{Time.current.utc.strftime('%Y%m%d%H%M')}"
      end

      def backoff_for(attempts)
        case attempts
        when 1 then 1.minute
        when 2 then 5.minutes
        else 30.minutes
        end
      end

      def rate_counter_value
        # Another process may have sent more than this one.
        [self.class.rate_counters[rate_limit_key].to_i, Rails.cache.read(rate_limit_key).to_i].max
      rescue StandardError
        self.class.rate_counters[rate_limit_key].to_i
      end
    end
  end
end
