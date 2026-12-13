# frozen_string_literal: true

module Escalated
  module Admin
    # Admin > Settings > MCP: whether agents may connect AI assistants, and
    # what those may do (docs/mcp.md).
    class McpSettingsController < Escalated::ApplicationController
      include Escalated::InertiaForms

      before_action :require_admin!

      def show
        render_page 'Escalated/Admin/Settings/Mcp', {
          settings: Escalated::Mcp::Settings.all,
          mcp_url: Escalated::Mcp::Settings.endpoint_url(request),
          connect_url: escalated.agent_mcp_path,
          update_url: escalated.admin_settings_update_mcp_path
        }
      end

      def update
        values = {}
        errors = {}
        Escalated::Mcp::Settings::KEYS.each do |key|
          value = boolean(params[key])
          if value.nil?
            errors[key] = params[key].nil? ? "The #{key} field is required." : "The #{key} field must be true or false."
          else
            values[key] = value
          end
        end
        return redirect_back_with_form_errors(errors, escalated.admin_settings_mcp_path) if errors.any?

        values.each { |key, value| Escalated::EscalatedSetting.set(key, value ? '1' : '0') }

        redirect_back_or_to escalated.admin_settings_mcp_path, flash: { success: 'MCP settings updated.' }
      end

      private

      # Laravel's `boolean` rule: true, false, 1, 0, '1' and '0'.
      def boolean(value)
        return true if [true, 1, '1', 'true'].include?(value)
        return false if [false, 0, '0', 'false'].include?(value)

        nil
      end
    end
  end
end
