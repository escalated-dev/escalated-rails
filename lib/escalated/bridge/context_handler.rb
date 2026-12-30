# frozen_string_literal: true

module Escalated
  module Bridge
    # Handles ctx.* callbacks coming from the plugin runtime.
    #
    # The plugin runtime sends JSON-RPC requests back to the host when plugin
    # code calls ctx.tickets.find(), ctx.config.all(), ctx.store.query(), etc.
    # This class translates those calls into native ActiveRecord operations and
    # returns the result.
    #
    # ctx.* callbacks are synchronous from the plugin's perspective: the plugin
    # awaits the promise and the host blocks the JSON-RPC read loop until the
    # ActiveRecord operation completes, then sends back the JSON-RPC response.
    class ContextHandler
      # ctx.tickets.create/update and ctx.replies.create, and the contract's
      # fields for every ctx write, live in ContractWrites.
      include ContractWrites

      # The plugin name that is currently executing (set before each dispatch).
      attr_writer :current_plugin

      # Reference back to the bridge for ctx.emit support.
      attr_writer :bridge

      # The user a call is served for (a widget badge is asked as the
      # viewer); nil means no user.
      attr_accessor :acting_user

      # Whether the runtime names the host call each ctx.* call belongs to.
      attr_writer :call_ids

      def initialize
        @current_plugin = ''
        @bridge         = nil
        @acting_user    = nil
        @call_ids       = false
      end

      # Run the block with ctx.* calls acting for this plugin and user, then
      # restore those of the call it is nested in.
      def serve(plugin, user: nil)
        before = [@current_plugin, @acting_user]
        @current_plugin = plugin
        @acting_user = user
        yield
      ensure
        @current_plugin, @acting_user = before
      end

      # Dispatch a ctx.* method call from the runtime to the appropriate handler.
      #
      # @param method [String]  e.g. "ctx.tickets.find"
      # @param params [Hash]
      # @return [Object]
      def call(method, params)
        # Made outside any host call, by a timer say: not the served user's.
        if @call_ids && @acting_user && !params.key?('host_call_id')
          return serve(@current_plugin) { call(method, params) }
        end

        refuse_inactive_plugin!(method, params)

        case method
        # Config
        when 'ctx.config.all' then config_all(params)
        when 'ctx.config.get' then config_get(params)
        when 'ctx.config.set' then config_set(params)

        # Store
        when 'ctx.store.get'     then store_get(params)
        when 'ctx.store.set'     then store_set(params)
        when 'ctx.store.query'   then store_query(params)
        when 'ctx.store.insert'  then store_insert(params)
        when 'ctx.store.update'  then store_update(params)
        when 'ctx.store.delete'  then store_delete(params)

        # Tickets
        when 'ctx.tickets.find'   then tickets_find(params)
        when 'ctx.tickets.query'  then tickets_query(params)
        when 'ctx.tickets.create' then tickets_create(params)
        when 'ctx.tickets.update' then tickets_update(params)

        # Replies
        when 'ctx.replies.find'   then replies_find(params)
        when 'ctx.replies.query'  then replies_query(params)
        when 'ctx.replies.create' then replies_create(params)

        # Contacts (users)
        when 'ctx.contacts.find'        then contacts_find(params)
        when 'ctx.contacts.findByEmail' then contacts_find_by_email(params)
        when 'ctx.contacts.create'      then contacts_create(params)

        # Tags
        when 'ctx.tags.all'    then tags_all
        when 'ctx.tags.create' then tags_create(params)

        # Departments
        when 'ctx.departments.all'  then departments_all
        when 'ctx.departments.find' then departments_find(params)

        # Agents
        when 'ctx.agents.all'  then agents_all
        when 'ctx.agents.find' then agents_find(params)

        # Broadcast
        when 'ctx.broadcast.toChannel' then broadcast_to_channel(params)
        when 'ctx.broadcast.toUser'    then broadcast_to_user(params)
        when 'ctx.broadcast.toTicket'  then broadcast_to_ticket(params)

        # Misc
        when 'ctx.emit'        then ctx_emit(params)
        when 'ctx.log'         then ctx_log(params)
        when 'ctx.currentUser' then current_user

        else
          raise "Unknown ctx method: #{method}"
        end
      end

      private

      # The runtime loads every installed plugin, active or not, and may
      # still hand an inactive one a hook: it gets no host data and makes no
      # writes. It may still log.
      def refuse_inactive_plugin!(method, params)
        return if method == 'ctx.log' || @bridge.nil?

        plugin = params['plugin'] || @current_plugin
        return unless plugin.is_a?(String) && (@bridge.manifests || {}).key?(plugin)
        return if SdkPluginActivation.active?(plugin)

        raise "Plugin #{plugin} is not active."
      end

      # -----------------------------------------------------------------------
      # Config
      # -----------------------------------------------------------------------

      def config_all(params)
        plugin = params['plugin'] || @current_plugin
        get_plugin_config(plugin)
      end

      def config_get(params)
        plugin = params['plugin'] || @current_plugin
        key    = params['key'] or raise ArgumentError, 'ctx.config.get requires key'
        get_plugin_config(plugin)[key]
      end

      def config_set(params)
        plugin = params['plugin'] || @current_plugin
        data   = params['data'] or raise ArgumentError, 'ctx.config.set requires data'
        set_plugin_config(plugin, data)
        nil
      end

      def get_plugin_config(plugin)
        record = Escalated::PluginStoreRecord
                 .where(plugin: plugin, collection: '__config__', key: '__config__')
                 .first

        return {} unless record

        record.data.is_a?(Hash) ? record.data : {}
      end

      def set_plugin_config(plugin, data)
        existing = get_plugin_config(plugin)
        merged   = existing.merge(data)

        Escalated::PluginStoreRecord.find_or_initialize_by(
          plugin: plugin,
          collection: '__config__',
          key: '__config__'
        ).tap do |r|
          r.data = merged
          r.save!
        end
      end

      # -----------------------------------------------------------------------
      # Store
      # -----------------------------------------------------------------------

      def store_get(params)
        plugin     = params['plugin'] || @current_plugin
        collection = params['collection'] or raise ArgumentError, 'ctx.store.get requires collection'
        key        = params['key'] or raise ArgumentError, 'ctx.store.get requires key'

        record = Escalated::PluginStoreRecord
                 .where(plugin: plugin, collection: collection, key: key)
                 .first

        record&.data
      end

      def store_set(params)
        plugin     = params['plugin'] || @current_plugin
        collection = params['collection'] or raise ArgumentError, 'ctx.store.set requires collection'
        key        = params['key'] or raise ArgumentError, 'ctx.store.set requires key'
        value      = params['value']

        Escalated::PluginStoreRecord.find_or_initialize_by(
          plugin: plugin,
          collection: collection,
          key: key
        ).tap do |r|
          r.data = value
          r.save!
        end

        nil
      end

      def store_query(params)
        plugin     = params['plugin'] || @current_plugin
        collection = params['collection'] or raise ArgumentError, 'ctx.store.query requires collection'
        filter     = params['filter'] || {}
        options    = params['options'] || {}

        query = Escalated::PluginStoreRecord
                .where(plugin: plugin, collection: collection)

        filter.each do |field, condition|
          if condition.is_a?(Hash)
            condition.each do |op, val|
              query = apply_json_operator(query, field, op, val)
            end
          else
            query = query.where(*store_condition(field, '=', condition))
          end
        end

        if options['orderBy']
          direction = options['order'].to_s.downcase == 'desc' ? 'DESC' : 'ASC'
          sortable = Escalated::Support::JsonQuery.sortable(store_connection, 'data', options['orderBy'])
          query = query.order(Arel.sql("#{sortable} #{direction}"))
        end

        query = query.limit(options['limit'].to_i) if options['limit']

        query.map { |r| { '_id' => r.id }.merge(r.data.is_a?(Hash) ? r.data : {}) }
      end

      def store_insert(params)
        plugin     = params['plugin'] || @current_plugin
        collection = params['collection'] or raise ArgumentError, 'ctx.store.insert requires collection'
        data       = params['data'] or raise ArgumentError, 'ctx.store.insert requires data'

        record = Escalated::PluginStoreRecord.create!(
          plugin: plugin,
          collection: collection,
          key: data['key'],
          data: data
        )

        { '_id' => record.id }.merge(record.data.is_a?(Hash) ? record.data : {})
      end

      def store_update(params)
        plugin     = params['plugin'] || @current_plugin
        collection = params['collection'] or raise ArgumentError, 'ctx.store.update requires collection'
        key        = params['key'] or raise ArgumentError, 'ctx.store.update requires key'
        data       = params['data'] or raise ArgumentError, 'ctx.store.update requires data'

        record = Escalated::PluginStoreRecord
                 .where(plugin: plugin, collection: collection, key: key)
                 .first!

        existing = record.data.is_a?(Hash) ? record.data : {}
        record.update!(data: existing.merge(data))

        { '_id' => record.id }.merge(record.data.is_a?(Hash) ? record.data : {})
      end

      def store_delete(params)
        plugin     = params['plugin'] || @current_plugin
        collection = params['collection'] or raise ArgumentError, 'ctx.store.delete requires collection'
        key        = params['key'] or raise ArgumentError, 'ctx.store.delete requires key'

        Escalated::PluginStoreRecord
          .where(plugin: plugin, collection: collection, key: key)
          .delete_all

        nil
      end

      STORE_OPERATORS = {
        '$gt' => '>', '$gte' => '>=', '$lt' => '<', '$lte' => '<=', '$ne' => '!=', '$in' => 'IN', '$nin' => 'NOT IN'
      }.freeze

      # Apply a MongoDB-style query operator to an ActiveRecord relation.
      def apply_json_operator(query, field, op, value)
        operator = STORE_OPERATORS[op] or raise ArgumentError, "Unsupported store query operator: #{op}"
        value = Array(value) if operator.include?('IN')

        query.where(*store_condition(field, operator, value))
      end

      # The field is a dotted path into the record's data. JsonQuery writes the
      # SQL for the database in use and raises ArgumentError for anything that
      # is not a plain path, since the path is part of the SQL text.
      def store_condition(field, operator, value)
        Escalated::Support::JsonQuery.condition(store_connection, 'data', field, operator, value)
      end

      def store_connection
        Escalated::PluginStoreRecord.connection
      end

      # -----------------------------------------------------------------------
      # Tickets
      # -----------------------------------------------------------------------

      def tickets_find(params)
        id     = params['id'] or raise ArgumentError, 'ctx.tickets.find requires id'
        ticket = Escalated::Ticket.find_by(id: id)
        ticket&.as_json
      end

      # ctx.tickets.query filter keys (plugin contract) and the column each
      # reads. Any other key is an error, never a column name.
      TICKET_FILTERS = {
        'id' => :id, 'reference' => :reference, 'status' => :status, 'priority' => :priority,
        'channel' => :channel, 'ticket_type' => :ticket_type, 'department_id' => :department_id,
        'requester_id' => :requester_id, 'contact_id' => :contact_id, 'assigned_to' => :assigned_to
      }.freeze

      # The most rows a ticket or reply query hands back.
      QUERY_LIMIT = 500

      def tickets_query(params)
        query = Escalated::Ticket.all
        contract_filter(params['filter'], TICKET_FILTERS.keys, 'ctx.tickets.query').each do |key, value|
          query = query.where(TICKET_FILTERS.fetch(key) => value)
        end

        query.order(:id).limit(QUERY_LIMIT).map(&:as_json)
      end

      # Equality filters on whitelisted keys, single values only.
      def contract_filter(filter, keys, method)
        filter ||= {}
        raise ArgumentError, "#{method} requires an object filter" unless filter.is_a?(Hash)

        filter.to_h { |key, value| [key.to_s, value] }.each do |key, value|
          raise ArgumentError, "#{method} cannot filter by \"#{key}\"" unless keys.include?(key)
          unless value.nil? || value.is_a?(String) || value.is_a?(Numeric) || [true, false].include?(value)
            raise ArgumentError, "#{method} filter \"#{key}\" must be a single value"
          end
        end
      end

      # -----------------------------------------------------------------------
      # Replies
      # -----------------------------------------------------------------------

      def replies_find(params)
        id    = params['id'] or raise ArgumentError, 'ctx.replies.find requires id'
        reply = Escalated::Reply.find_by(id: id)
        reply&.as_json
      end

      # ctx.replies.query filters on ticket_id, is_internal and type
      # (reply, note or system: this engine stores the type as two flags).
      def replies_query(params)
        query = Escalated::Reply.all
        contract_filter(params['filter'], %w[ticket_id is_internal type], 'ctx.replies.query').each do |key, value|
          query = case key
                  when 'ticket_id' then query.where(ticket_id: value)
                  when 'is_internal' then query.where(is_internal: [true, 1, '1', 'true'].include?(value))
                  else reply_type_scope(query, value.to_s)
                  end
        end

        query.order(:id).limit(QUERY_LIMIT).map(&:as_json)
      end

      def reply_type_scope(query, type)
        case type
        when 'note' then query.where(is_internal: true)
        when 'system' then query.where(is_internal: false, is_system: true)
        when 'reply' then query.where(is_internal: false, is_system: false)
        else query.none
        end
      end

      # -----------------------------------------------------------------------
      # Contacts (users)
      # -----------------------------------------------------------------------

      def contacts_find(params)
        id    = params['id'] or raise ArgumentError, 'ctx.contacts.find requires id'
        model = Escalated.configuration.user_model
        user  = model.find_by(id: id)
        user&.as_json
      end

      def contacts_find_by_email(params)
        email = params['email'] or raise ArgumentError, 'ctx.contacts.findByEmail requires email'
        model = Escalated.configuration.user_model
        user  = model.find_by(email: email)
        user&.as_json
      end

      def contacts_create(params)
        data  = contract_fields(params['data'], CONTACT_CREATE_FIELDS, 'ctx.contacts.create')
        model = Escalated.configuration.user_model
        user  = model.create!(data.slice(*CONTACT_CREATE_FIELDS))
        user.as_json
      end

      # -----------------------------------------------------------------------
      # Tags
      # -----------------------------------------------------------------------

      def tags_all
        Escalated::Tag.all.map(&:as_json)
      end

      def tags_create(params)
        data = contract_fields(params['data'], TAG_CREATE_FIELDS, 'ctx.tags.create')
        name = optional_text(data, 'name', 'ctx.tags.create') or raise ArgumentError, 'ctx.tags.create requires name'
        tag  = Escalated::Tag.create!(data.slice('slug', 'color').compact.merge('name' => name))
        tag.as_json
      end

      # -----------------------------------------------------------------------
      # Departments
      # -----------------------------------------------------------------------

      def departments_all
        Escalated::Department.all.map(&:as_json)
      end

      def departments_find(params)
        id         = params['id'] or raise ArgumentError, 'ctx.departments.find requires id'
        department = Escalated::Department.find_by(id: id)
        department&.as_json
      end

      # -----------------------------------------------------------------------
      # Agents
      # -----------------------------------------------------------------------

      def agents_all
        model = Escalated.configuration.user_model
        model.all.map(&:as_json)
      end

      def agents_find(params)
        id    = params['id'] or raise ArgumentError, 'ctx.agents.find requires id'
        model = Escalated.configuration.user_model
        user  = model.find_by(id: id)
        user&.as_json
      end

      # -----------------------------------------------------------------------
      # Broadcast
      # -----------------------------------------------------------------------

      def broadcast_to_channel(params)
        channel = params['channel'] or raise ArgumentError, 'ctx.broadcast.toChannel requires channel'
        event   = params['event'] or raise ArgumentError, 'ctx.broadcast.toChannel requires event'
        data    = params['data'] || {}

        ActionCable.server.broadcast(channel, { event: event, data: data })
        nil
      end

      def broadcast_to_user(params)
        user_id = params['userId'] or raise ArgumentError, 'ctx.broadcast.toUser requires userId'
        event   = params['event'] or raise ArgumentError, 'ctx.broadcast.toUser requires event'
        data    = params['data'] || {}

        ActionCable.server.broadcast("private-user.#{user_id}", { event: event, data: data })
        nil
      end

      def broadcast_to_ticket(params)
        ticket_id = params['ticketId'] or raise ArgumentError, 'ctx.broadcast.toTicket requires ticketId'
        event     = params['event'] or raise ArgumentError, 'ctx.broadcast.toTicket requires event'
        data      = params['data'] || {}

        ActionCable.server.broadcast("private-ticket.#{ticket_id}", { event: event, data: data })
        nil
      end

      # -----------------------------------------------------------------------
      # Misc
      # -----------------------------------------------------------------------

      def ctx_emit(params)
        hook = params['hook'] or raise ArgumentError, 'ctx.emit requires hook'
        data = params['data'] || {}

        # A plugin may not impersonate a host event or lifecycle action.
        if Escalated::Services::PluginActions.reserved?(hook)
          Rails.logger.warn("[Escalated::ContextHandler] dropped ctx.emit of reserved hook #{hook} " \
                            "from #{@current_plugin}")
          return nil
        end

        Escalated::Services::PluginActions.guard(hook) { @bridge&.dispatch_action(hook, data) }
        nil
      end

      def ctx_log(params)
        level   = params['level'] || 'info'
        message = params['message'] || ''
        context = (params['data'] || {}).merge('plugin' => params['plugin'] || @current_plugin)

        case level
        when 'debug' then Rails.logger.debug { "[Plugin] #{message} #{context}" }
        when 'warn', 'warning' then Rails.logger.warn("[Plugin] #{message} #{context}")
        when 'error' then Rails.logger.error("[Plugin] #{message} #{context}")
        else Rails.logger.info("[Plugin] #{message} #{context}")
        end

        nil
      end

      def current_user
        user = @acting_user
        return nil unless user

        {
          'id' => user.id,
          'name' => user.respond_to?(:name) ? user.name : nil,
          'email' => user.respond_to?(:email) ? user.email : nil
        }
      end
    end
  end
end
