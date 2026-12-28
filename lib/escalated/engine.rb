# frozen_string_literal: true

module Escalated
  class Engine < ::Rails::Engine
    isolate_namespace Escalated

    initializer 'escalated.configuration' do |app|
      # Allow host app to configure Escalated before boot
    end

    initializer 'escalated.i18n' do
      # Load translations in priority order so the *last* path wins per
      # Rails I18n's load semantics:
      #
      #   1. Central translations from the escalated-locale gem
      #      (canonical source of truth for the whole portfolio).
      #   2. Plugin-local config/locales/*.yml — these override central
      #      keys, allowing per-host customization without forking the
      #      shared gem.
      #
      # Host applications can still place their own files in
      # config/locales/ to override either source.
      begin
        central_spec = Gem::Specification.find_by_name('escalated-locale')
        central_path = File.join(central_spec.gem_dir, 'locales')
        config.i18n.load_path += Dir[File.join(central_path, '*.yml')] if File.directory?(central_path)
      rescue Gem::LoadError
        # The central gem is optional at boot — if it's not yet installed
        # (e.g. during early CI before publish) fall back to plugin-local
        # translations only. A warning is logged so this isn't silent.
        warn '[Escalated::Engine] escalated-locale gem not found; ' \
             'using plugin-local translations only.'
      end

      config.i18n.load_path += Dir[root.join('config', 'locales', '*.yml')]
      config.i18n.load_path += Dir[root.join('config', 'locales', 'overrides', '*.yml')]
      config.i18n.fallbacks = true
    end

    initializer 'escalated.assets' do |app|
      next unless Escalated.configuration.ui_enabled?

      # Make engine assets available to host app
      app.config.assets.precompile += %w[escalated_manifest.js] if app.config.respond_to?(:assets)
    end

    # The engine's migrations run from the gem unless the host copied them.
    # Escalated::MigrationPaths lists each one once when it did, and keeps
    # migrations added by later releases pending either way.
    initializer 'escalated.migrations' do |app|
      unless ActiveRecord::MigrationContext < Escalated::MigrationContextFiles
        ActiveRecord::MigrationContext.prepend(Escalated::MigrationContextFiles)
      end
      next if app.root == root

      paths = app.config.paths['db/migrate']
      Escalated::MigrationPaths.engine_paths.each { |dir| paths << dir unless paths.expanded.include?(dir) }
    end

    # Two-factor recovery codes, also in a logged URL. The short name `code` is
    # left to the host; Escalated's own actions filter it.
    initializer 'escalated.filter_parameters' do |app|
      app.config.filter_parameters += [/\Arecovery_code\z/]
    end

    initializer 'escalated.pundit' do
      ActiveSupport.on_load(:action_controller) do
        # Pundit policies are auto-discovered via namespace
      end
    end

    # Every login must pass the two-factor challenge again: clear the mark when
    # Warden (Devise) signs someone in or out. Hosts on other authentication
    # call Escalated::Support::TwoFactorSession.forget(session) themselves.
    config.after_initialize do
      if defined?(Warden::Manager)
        Warden::Manager.after_set_user(except: :fetch) do |_user, auth, _opts|
          Escalated::Support::TwoFactorSession.forget(auth.request.session)
        end
        Warden::Manager.before_logout do |_user, auth, _opts|
          Escalated::Support::TwoFactorSession.forget(auth.request.session)
        end
      end
    end

    # escalated_route_helper_tag and escalated_admin_navigation, for the
    # host's layouts.
    initializer 'escalated.route_helper' do
      ActiveSupport.on_load(:action_view) { include Escalated::RouteListHelper }
    end

    initializer 'escalated.append_routes' do |app|
      app.routes.append do
        # While the admin is embedded in the host's admin panel (ADR
        # 2026-11-05-embeddable-admin) the engine is mounted at the root and
        # draws route_prefix itself, so the admin can move under the host's
        # prefix while every other route keeps its URL. Unmatched requests
        # fall through to the host's later routes either way.
        if Escalated::Support::EmbedConfig.enabled?
          mount Escalated::Engine, at: '/'
        else
          mount Escalated::Engine, at: "/#{Escalated.configuration.route_prefix}"
        end
      end
    end

    # iframe framing headers for the embedded admin, at the top of the host's
    # Rack stack so they are applied after any host middleware. Only while
    # embedding is on: otherwise the stack is untouched.
    initializer 'escalated.embed_frame_headers', after: :load_config_initializers do |app|
      Escalated::Engine.install_embed_frame_headers(app.config.middleware)
    end

    def self.install_embed_frame_headers(middleware)
      return unless Escalated::Support::EmbedConfig.enabled?

      middleware.insert_before(0, Escalated::EmbedFrameHeaders)
    end

    initializer 'escalated.api_routes' do |app|
      # Conditionally load API routes when api_enabled is true.
      # These are mounted directly on the host app (not inside the engine mount)
      # so they can use ActionController::API without CSRF.
      app.routes.append do
        # The MCP server (docs/mcp.md): drawn whether or not the staff API is
        # on; it answers 404 until an admin turns MCP on.
        scope Escalated.configuration.api_prefix, module: 'escalated/api', as: 'escalated_api' do
          match 'mcp', to: 'mcp#handle', via: %i[get post delete], as: :mcp
        end

        if Escalated.configuration.api_enabled
          scope Escalated.configuration.api_prefix, module: 'escalated/api/v1', as: 'escalated_api_v1' do
            post 'auth/validate', to: 'auth#validate'
            get 'meta', to: 'browser_extensions#meta'
            post 'auth/exchange', to: 'browser_extensions#exchange'
            post 'auth/revoke', to: 'browser_extensions#revoke'
            post 'auth/login', to: 'auth#login'
            post 'auth/register', to: 'auth#register'
            post 'auth/logout', to: 'auth#logout'
            post 'auth/refresh', to: 'auth#refresh'
            get 'auth/me', to: 'auth#me'
            patch 'auth/profile', to: 'auth#profile'
            get 'dashboard', to: 'dashboard#index'

            resources :tickets, param: :reference, only: %i[index show create destroy] do
              member do
                post :reply
                patch :status
                patch :priority
                post :assign
                post :follow
                post :apply_macro
                post 'macro', action: :apply_macro
                post 'actions/:action_key', action: :custom_action
                post :tags
              end
            end

            get 'agents', to: 'resources#agents'
            get 'departments', to: 'resources#departments'
            get 'tags', to: 'resources#tags'
            get 'canned-responses', to: 'resources#canned_responses'
            get 'macros', to: 'resources#macros'
            get 'realtime/config', to: 'resources#realtime_config'

            # The mobile guest API (escalated-developer-context
            # domain-model/mobile-guest-api.md). {token} is the guest grant.
            scope 'mobile/guest', controller: 'mobile_guest', as: 'mobile_guest', format: false do
              post 'verification', action: :request_verification, as: :verification
              post 'lookup', action: :lookup, as: :lookup
              post 'tickets', action: :create_ticket, as: :tickets
              get 'tickets/:token', action: :show_ticket, as: :ticket, constraints: { token: %r{[^/]+} }
              post 'tickets/:token/replies', action: :reply, as: :ticket_replies, constraints: { token: %r{[^/]+} }
            end
          end
        end
      end
    end

    initializer 'escalated.newsletter_routes' do |app|
      app.routes.append do
        scope 'escalated/n', module: 'escalated', as: 'escalated_newsletters_public' do
          get 'o/:token', to: 'newsletter_tracking#open', as: :open,
                          constraints: { token: /[A-Za-z0-9._-]+/ }
          get 'c/:token', to: 'newsletter_tracking#click', as: :click,
                          constraints: { token: /[A-Za-z0-9_-]+/ }
          get 'u/:token', to: 'newsletter_unsubscribe#show', as: :unsubscribe,
                          constraints: { token: /[A-Za-z0-9_-]+/ }
          post 'u/:token', to: 'newsletter_unsubscribe#store', as: :unsubscribe_store,
                           constraints: { token: /[A-Za-z0-9_-]+/ }
          get 'v/:token', to: 'newsletter_view_in_browser#show', as: :view,
                          constraints: { token: /[A-Za-z0-9_-]+/ }
        end

        scope 'escalated/webhooks/newsletter', module: 'escalated' do
          post 'postmark', to: 'newsletter_esp_webhook#postmark'
          post 'mailgun', to: 'newsletter_esp_webhook#mailgun'
          post 'ses', to: 'newsletter_esp_webhook#ses'
          post 'sendgrid', to: 'newsletter_esp_webhook#sendgrid'
        end
      end
    end

    initializer 'escalated.inertia' do
      next unless Escalated.configuration.ui_enabled?

      ActiveSupport.on_load(:action_controller) do
        # Configure Inertia shared data at engine level
      end
    end

    # Set default plugins_path to Rails.root/lib/escalated/plugins when not
    # explicitly configured. Must run after the host app has booted so
    # Rails.root is available.
    initializer 'escalated.plugins_path', after: :load_config_initializers do |app|
      if Escalated.configuration.plugins_path.nil?
        Escalated.configuration.plugins_path = app.root.join('lib', 'escalated', 'plugins').to_s
      end
    end

    # Wire the WorkflowEngine to the NotificationService's event stream
    # (via ActiveSupport::Notifications). Without this subscription the
    # engine is defined but never invoked — matching the fix pattern
    # applied in escalated-nestjs and the ProcessWorkflows listener in
    # escalated-laravel.
    config.after_initialize do
      Escalated::Services::WorkflowSubscriber.subscribe!
      Escalated::Services::CustomActionSubscriber.subscribe!
    end

    # Load active plugins after the host app has finished booting so all
    # models, routes, and services are available to plugin code.
    config.after_initialize do
      if Escalated.configuration.plugins_enabled?
        begin
          Escalated::Services::PluginService.load_active_plugins
        rescue StandardError => e
          Rails.logger.error("[Escalated::Engine] Failed to load plugins: #{e.message}")
        end
      end

      # Boot the SDK plugin bridge (Node.js runtime) if configured.
      # This is intentionally after the Ruby plugin system so both can coexist.
      if Escalated.configuration.respond_to?(:sdk_plugins_enabled) &&
         Escalated.configuration.sdk_plugins_enabled
        begin
          Escalated.plugin_bridge.boot
        rescue StandardError => e
          Rails.logger.error("[Escalated::Engine] Failed to boot plugin bridge: #{e.message}")
        end
      end

      # Register bridge hook callbacks so every host-side hook is also
      # forwarded to the Node.js runtime (when the bridge is booted).
      Escalated::Engine.register_bridge_hooks
    end

    # Register bridge forwarding callbacks for every action hook in the
    # HookRegistry.  Each callback forwards the event to the Node.js runtime
    # via PluginBridge#dispatch_action.  This method is idempotent — it only
    # adds callbacks once and is safe to call multiple times.
    # Hooks that are host override points rather than events. A callback on
    # one changes what the engine does -- "import.run_async" replaces how an
    # import is queued -- so a forwarding callback here would switch the
    # default off for every host: imports were handed to the bridge and never
    # ran.
    BRIDGE_SKIPPED_ACTIONS = %w[import.run_async].freeze

    def self.register_bridge_hooks
      return if @bridge_hooks_registered

      Escalated::Services::HookRegistry.actions.each_key do |hook|
        next if BRIDGE_SKIPPED_ACTIONS.include?(hook)
        # SDK plugins see dotted names only (plugin contract). The Ruby hook
        # names (ticket_created, reply_added, ...) stay for Ruby plugins; the
        # canonical events reach the runtime through PluginActions.
        next unless hook.include?('.')

        Escalated.hooks.add_action(hook, priority: 100) do |*args|
          bridge = Escalated.plugin_bridge
          next unless bridge.booted?

          # Serialize args to a plain hash/array for JSON transport.
          event = { 'args' => args.map { |a| a.respond_to?(:as_json) ? a.as_json : a } }
          bridge.dispatch_action(hook, event)
        end
      end

      @bridge_hooks_registered = true
    end

    config.generators do |g|
      g.test_framework :rspec
      g.fixture_replacement :factory_bot, dir: 'spec/factories'
    end

    # No rake_tasks block: Rails::Engine already loads every lib/tasks/**/*.rake
    # into the host. Loading the import and chat files a second time here gave
    # each of their tasks a second copy of its body, so each ran twice.
  end
end
