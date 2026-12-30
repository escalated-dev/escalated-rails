# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'

module Escalated
  module Services
    class NotificationService
      class << self
        # Run the block once every open transaction has committed, never after
        # a rollback; at once when none is open. What it announces is saved by
        # then, so a deferred block that raises is logged.
        def after_commit
          deferred = false
          ActiveRecord.after_all_transactions_commit do
            yield
          rescue StandardError => e
            raise unless deferred

            Rails.logger.error("[Escalated::NotificationService] Announcement failed: #{e.class}: #{e.message}")
          end
          deferred = true
        end

        # dispatch after the commit. Webhooks, plugins and the conditions of
        # workflows still get the ticket as it is now, as :ticket_at_event.
        def dispatch_after_commit(event, payload)
          at_event = nil
          after_commit { dispatch(event, at_event ? payload.merge(ticket_at_event: at_event) : payload) }
          at_event = snapshot(payload[:ticket])
        end

        # A copy of the ticket as it is now.
        def snapshot(ticket)
          ticket.is_a?(Escalated::Ticket) ? ticket.class.instantiate(ticket.attributes_for_database) : ticket
        end

        def dispatch(event, payload = {})
          # Suppress all notifications during a bulk import to avoid triggering
          # SLA timers, automations, and outbound emails for imported records.
          return if Escalated::Support::ImportContext.importing?

          send_webhook(event, payload) if webhook_configured?
          dispatch_webhooks(event, payload)
          notify_followers(event, payload) if should_notify_followers?(event)
          instrument_event(event, payload)
          fire_hooks(event, payload)
          PluginActions.deliver(event, payload.merge(ticket: payload[:ticket_at_event] || payload[:ticket]))
          # The agents' in-app notifications (ADR 2026-11-05-agent-panel-data).
          AgentNotificationFeed.deliver(event, payload)
        end

        def send_webhook(event, payload)
          return unless webhook_configured?

          webhook_payload = build_webhook_payload(event, payload)

          Thread.new do
            uri = URI.parse(Escalated.configuration.webhook_url)
            http = Net::HTTP.new(uri.hostname, uri.port)
            http.use_ssl = uri.scheme == 'https'
            http.open_timeout = 10
            http.read_timeout = 10

            body = webhook_payload.to_json
            # request_uri rather than path: path drops the query string, and is
            # empty for a bare host, which Net::HTTP refuses.
            request = Net::HTTP::Post.new(uri.request_uri)
            request['Content-Type'] = 'application/json'
            request['User-Agent'] = 'Escalated-Webhook/0.1.0'
            request['X-Escalated-Event'] = event.to_s
            signature = compute_signature(body)
            request['X-Escalated-Signature'] = signature if signature
            request.body = body

            response = http.request(request)

            unless response.is_a?(Net::HTTPSuccess)
              Rails.logger.warn(
                "[Escalated::NotificationService] Webhook returned #{response.code} for event #{event}"
              )
            end
          rescue StandardError => e
            Rails.logger.error(
              "[Escalated::NotificationService] Webhook failed for event #{event}: #{e.message}"
            )
          end
        end

        private

        def webhook_configured?
          Escalated.configuration.webhook_url.present?
        end

        # Admin-configured webhooks (Escalated::Webhook), each delivered in its
        # own job. A failure here must not fail the change that raised the event.
        def dispatch_webhooks(event, payload)
          names = WebhookDispatcher.events_for(event, payload)
          return if names.empty?

          data = JSON.parse(build_webhook_payload(event, payload)[:data].to_json)
          dispatcher = WebhookDispatcher.new
          names.each { |name| dispatcher.dispatch_later(name, data) }
        rescue StandardError => e
          Rails.logger.error(
            "[Escalated::NotificationService] Webhook dispatch failed for event #{event}: #{e.message}"
          )
        end

        def build_webhook_payload(event, payload)
          data = {
            event: event.to_s,
            timestamp: Time.current.iso8601,
            data: {}
          }

          if payload[:ticket]
            ticket = payload[:ticket_at_event] || payload[:ticket]
            data[:data][:ticket] = {
              id: ticket.respond_to?(:id) ? ticket.id : nil,
              reference: ticket.respond_to?(:reference) ? ticket.reference : nil,
              subject: ticket.respond_to?(:subject) ? ticket.subject : nil,
              status: ticket.respond_to?(:status) ? ticket.status : nil,
              priority: ticket.respond_to?(:priority) ? ticket.priority : nil
            }
          end

          if payload[:reply]
            reply = payload[:reply]
            data[:data][:reply] = {
              id: reply.respond_to?(:id) ? reply.id : nil,
              is_internal: reply.respond_to?(:is_internal) ? reply.is_internal : nil
            }
          end

          if payload[:agent]
            agent = payload[:agent]
            data[:data][:agent] = {
              id: agent.respond_to?(:id) ? agent.id : nil,
              email: agent.respond_to?(:email) ? agent.email : nil
            }
          end

          # Include any extra scalar values
          payload.each do |key, value|
            next if %i[ticket reply agent rule recipients].include?(key)

            scalar = value.is_a?(String) || value.is_a?(Symbol) ||
                     value.is_a?(Numeric) || value.is_a?(TrueClass) ||
                     value.is_a?(FalseClass)
            if scalar
              data[:data][key] =
                value
            end
          end

          data
        end

        # Signed with webhook_secret, or hosted_api_key when that is all there is.
        # With neither the request goes unsigned: a signature made with a key
        # anyone can read in the gem source proves nothing to the receiver.
        def compute_signature(body)
          key = Escalated.configuration.webhook_secret.presence || Escalated.configuration.hosted_api_key.presence
          return nil unless key

          OpenSSL::HMAC.hexdigest('SHA256', key, body)
        end

        def should_notify_followers?(event)
          %i[reply_added status_changed ticket_assigned priority_changed].include?(event)
        end

        def notify_followers(event, payload)
          ticket = payload[:ticket]
          return unless ticket.respond_to?(:followers)

          reply = payload[:reply]
          actor = payload[:agent]
          # Internal notes are never emailed to anyone.
          return if event == :reply_added && reply.respond_to?(:is_internal) && reply.is_internal
          return if event == :reply_added && ticket.try(:is_live_chat)

          Array(ticket.followers).uniq.each do |follower|
            # Skip the actor (person who performed the action)
            next if actor && follower.id == actor.id
            # Skip the reply author
            next if reply.respond_to?(:author) && reply.author == follower
            # Skip the assignee (they already get notified separately)
            next if ticket.respond_to?(:assigned_to) && ticket.assigned_to == follower.id
            # Skip the requester (they already get notified separately)
            next if ticket.respond_to?(:requester) && ticket.requester == follower

            next unless Escalated.configuration.notification_channels.include?(:email)

            # Each mail goes to the follower, not to the mailer's default
            # recipient (the requester or assignee).
            begin
              case event
              when :reply_added
                Escalated::TicketMailer.reply_received(ticket, reply, follower).deliver_later
              when :status_changed
                Escalated::TicketMailer.status_changed(ticket, follower).deliver_later
              when :ticket_assigned
                Escalated::TicketMailer.ticket_assigned(ticket, follower).deliver_later
              when :priority_changed
                # Priority change notification to followers
                Escalated::TicketMailer.status_changed(ticket, follower).deliver_later
              end
            rescue StandardError => e
              Rails.logger.warn(
                "[Escalated::NotificationService] Follower notification failed for #{follower.id}: #{e.message}"
              )
            end
          end
        rescue StandardError => e
          Rails.logger.warn(
            "[Escalated::NotificationService] Follower notification dispatch failed: #{e.message}"
          )
        end

        def instrument_event(event, payload)
          ActiveSupport::Notifications.instrument("escalated.notification.#{event}", payload)
        end

        # The HookRegistry action hooks an event stands for, called with the
        # arguments the registry documents. Ruby plugins receive them through
        # Escalated.hooks, and the engine forwards each one to the Node plugin
        # runtime. A hook that raises is logged; the change it reports stands.
        def fire_hooks(event, payload)
          hook_calls(event, payload).each do |hook, *args|
            Escalated.hooks.do_action(hook, *args)
          rescue StandardError => e
            Rails.logger.error("[Escalated::NotificationService] #{hook} hook failed: #{e.message}")
          end
        end

        def hook_calls(event, payload)
          ticket = payload[:ticket]
          actor = payload[:actor]

          case event.to_sym
          when :ticket_created then [['ticket_created', ticket]]
          when :ticket_updated then [['ticket_updated', ticket, actor]]
          when :status_changed then status_hook_calls(ticket, payload[:old_status], payload[:status], actor)
          when :ticket_assigned then [['ticket_assigned', ticket, payload[:agent]]]
          when :reply_added then [['reply_added', ticket, payload[:reply]]]
          when :priority_changed
            [['ticket_priority_changed', ticket, payload[:old_priority]&.to_s, payload[:priority].to_s, actor]]
          when :department_changed
            [['ticket_department_changed', ticket, payload[:old_department], payload[:department], actor]]
          else []
          end
        end

        def status_hook_calls(ticket, old_status, new_status, actor)
          new_status = new_status.to_s
          calls = [['ticket_status_changed', ticket, old_status&.to_s, new_status, actor]]
          calls << ['ticket_closed', ticket, actor] if new_status == 'closed'
          calls << ['ticket_reopened', ticket, actor] if new_status == 'reopened'
          calls
        end
      end
    end
  end
end
