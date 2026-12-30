# frozen_string_literal: true

require 'escalated/broadcasting'
require 'escalated/support/embed_config'
require 'escalated/support/admin_navigation'
require 'escalated/embed_frame_headers'
require 'escalated/engine'
require 'escalated/migration_paths'
require 'escalated/configuration'
require 'escalated/route_list'
require 'escalated/route_list_helper'
require 'escalated/ticket_access'
require 'escalated/attachment_access'
require 'escalated/guest_access'
require 'escalated/event_names'
require 'escalated/user_key'
require 'escalated/ticket_action_registry'
require 'escalated/ticket_subject_types'
require 'escalated/ticket_serializer'
require 'escalated/scheduler_health'
require 'escalated/setup_check'
require 'escalated/manager'
require 'escalated/support/hook_manager'
require 'escalated/support/json_query'
require 'escalated/support/import_context'
require 'escalated/support/import_credentials'
require 'escalated/support/outbound_url'
require 'escalated/support/cloud_vocabulary'
require 'escalated/support/widget_origins'
require 'escalated/support/widget_metadata'
require 'escalated/support/secret_mask'
require 'escalated/support/access_features'
require 'escalated/support/ticket_list_filters'
require 'escalated/support/route_permissions'
require 'escalated/support/sealed_value'
require 'escalated/support/two_factor_session'
require 'escalated/support/sso_handoff'
require 'escalated/mcp/settings'
require 'escalated/mcp/reply_source'
require 'escalated/mcp/errors'
require 'escalated/mcp/ticket_presenter'
require 'escalated/mcp/tool'
require 'escalated/mcp/tools/list_tickets'
require 'escalated/mcp/tools/get_ticket'
require 'escalated/mcp/tools/search_knowledge_base'
require 'escalated/mcp/tools/list_canned_responses'
require 'escalated/mcp/tools/add_internal_note'
require 'escalated/mcp/tools/reply_to_customer'
require 'escalated/mcp/tools/update_ticket'
require 'escalated/mcp/server'
require 'escalated/ai/settings'
require 'escalated/ai/provider_error'
require 'escalated/ai/http_driver'
require 'escalated/ai/openai_compatible_driver'
require 'escalated/ai/anthropic_driver'
require 'escalated/ai/ticket_context'
require 'escalated/ai/assist'
require 'escalated/import_adapter'
require 'escalated/mail/message_id_util'
require 'escalated/mail/address_parser'
require 'escalated/mail/inbound_message'
require 'escalated/mail/sender_authentication'
require 'escalated/mail/quoted_reply'
require 'escalated/support/inbound_email_settings'
require 'escalated/mail/adapters/base_adapter'
require 'escalated/mail/adapters/mailgun_adapter'
require 'escalated/mail/adapters/postmark_adapter'
require 'escalated/mail/adapters/ses_adapter'
require 'escalated/mail/adapters/imap_adapter'
require 'escalated/services/agent_inbox'
require 'escalated/services/agent_notification_feed'
require 'escalated/services/customer_presence_tracker'
require 'escalated/services/ticket_reads'
require 'escalated/agent_status'
require 'escalated/services/assignment_service'
require 'escalated/services/attachment_service'
require 'escalated/services/automation_runner'
require 'escalated/services/business_hours_calculator'
require 'escalated/services/capacity_service'
require 'escalated/services/chat_availability_service'
require 'escalated/services/chat_routing_service'
require 'escalated/services/chat_session_service'
require 'escalated/services/data_retention_service'
require 'escalated/services/escalation_service'
require 'escalated/services/guest_email_verification'
require 'escalated/services/hook_registry'
require 'escalated/services/import_service'
require 'escalated/services/agent_email_reply_service'
require 'escalated/services/inbound_email_service'
require 'escalated/services/macro_service'
require 'escalated/services/notification_service'
require 'escalated/services/plugin_actions'
require 'escalated/services/plugin_cron'
require 'escalated/services/plugin_service'
require 'escalated/services/plugin_ui_service'
require 'escalated/services/reporting_service'
require 'escalated/services/skill_routing_service'
require 'escalated/services/sla_service'
require 'escalated/services/sso_service'
require 'escalated/services/ticket_merge_service'
require 'escalated/services/ticket_service'
require 'escalated/services/two_factor_service'
require 'escalated/services/webhook_dispatcher'
require 'escalated/services/workflow_subscriber'
require 'escalated/services/custom_action_subscriber'
require 'escalated/ui_renderer'
require 'escalated/bridge/json_rpc_client'
require 'escalated/bridge/contract_writes'
require 'escalated/bridge/context_handler'
require 'escalated/bridge/sdk_plugin_routes'
require 'escalated/bridge/sdk_plugin_activation'
require 'escalated/bridge/plugin_bridge'

module Escalated
  class << self
    attr_writer :configuration, :ui_renderer, :ticket_action_registry

    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
    end

    # Escalated.configuration.embed_admin(...): embed the admin in the host's
    # own admin panel (optional; docs/embedding-admin.md).
    def embed_admin(**)
      configuration.embed_admin(**)
    end

    # Escalated's admin menu for +user+, for a host to render in its own
    # sidebar: key, label, route, url, icon, position, active, badge, plugin,
    # children. Filtered by the admin gate, feature switches and route
    # permissions, with plugin admin items. +request+ (or +path+) marks the
    # active item. Works whether or not embedding is on; the views get it as
    # escalated_admin_navigation.
    def admin_navigation(user, request = nil, path: nil)
      Support::AdminNavigation.for(user, request, path: path)
    end

    # rubocop:disable-next Rails/Delegate -- `delegate :driver, to: :Manager` calls #Manager on the singleton class, not Escalated::Manager.
    def driver
      Manager.driver
    end

    # Global UI renderer instance.
    #
    # Defaults to InertiaRenderer when ui_enabled is true.
    # Raises RuntimeError when UI is disabled and no custom renderer is set.
    #
    # @return [Escalated::UiRenderer::Base]
    def ui_renderer
      @ui_renderer ||= if configuration.ui_enabled?
                         UiRenderer::InertiaRenderer.new
                       else
                         raise 'Escalated UI is disabled. Set ui_enabled=true or assign a custom Escalated.ui_renderer.'
                       end
    end

    def table_name(name)
      "#{configuration.table_prefix}#{name}"
    end

    # Global HookManager instance.
    #
    # Usage:
    #   Escalated.hooks.add_action('ticket_created') { |ticket| ... }
    #   Escalated.hooks.do_action('ticket_created', ticket)
    #   Escalated.hooks.add_filter('ticket_list_query') { |query| query.where(priority: :high) }
    #   filtered = Escalated.hooks.apply_filters('ticket_list_query', query)
    #
    # @return [Escalated::Support::HookManager]
    def hooks
      @hooks ||= Support::HookManager.new
    end

    # Global custom ticket action registry, populated from
    # configuration.ticket_actions on first access.
    #
    # @return [Escalated::TicketActionRegistry]
    def ticket_action_registry
      @ticket_action_registry ||= TicketActionRegistry.from_config(configuration.ticket_actions)
    end

    # Global PluginUIService instance for registering UI extensions.
    #
    # Usage:
    #   Escalated.plugin_ui.add_menu_item(label: 'Reports', route: '/reports')
    #   Escalated.plugin_ui.add_dashboard_widget(title: 'Stats', component: 'StatsWidget')
    #   Escalated.plugin_ui.add_page_component('ticket.show', 'sidebar', component: 'MyWidget')
    #
    # @return [Escalated::Services::PluginUIService]
    def plugin_ui
      @plugin_ui ||= Services::PluginUIService.new
    end

    # Global PluginBridge instance.
    #
    # Provides access to the Node.js plugin runtime for SDK plugins.
    # The bridge is booted lazily — calling this before boot returns the
    # unbooted instance (safe: all public methods guard against this state).
    #
    # @return [Escalated::Bridge::PluginBridge]
    def plugin_bridge
      @plugin_bridge ||= Bridge::PluginBridge.new
    end

    # Reset hooks, plugin UI, and bridge (useful for testing).
    #
    # @return [void]
    def reset_plugins!
      @hooks         = Support::HookManager.new
      @plugin_ui     = Services::PluginUIService.new
      @plugin_bridge = Bridge::PluginBridge.new
      @ui_renderer   = nil
    end
  end
end
