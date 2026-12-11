# frozen_string_literal: true

module Escalated
  module Mcp
    # One MCP tool. Tools run as the agent who owns the token: ticket lookups
    # go through the ticket visibility scope and the ticket policy, and writes
    # go through the same services as the agent UI.
    #
    # A subclass defines name, title, description, `properties` (the JSON
    # Schema of its arguments), `rules` (how each argument is checked) and
    # `handle`.
    class Tool
      REFERENCE = { type: 'string', description: 'The ticket reference, e.g. ESC-1042, or its numeric id.' }.freeze

      def required
        []
      end

      # Hints only: clients must not rely on them.
      def annotations
        { readOnlyHint: true, openWorldHint: false }
      end

      # Whether the admin settings offer this tool. Off: not listed, and a
      # call fails with disabled_message.
      def enabled?
        true
      end

      def disabled_message
        "The #{name} tool is turned off by your Escalated admin."
      end

      # The permission slugs a call with these arguments needs while roles &
      # permissions is on.
      def permissions_for(_arguments)
        %w[ticket.view]
      end

      # Whether tools/list shows the tool to an agent with these permissions.
      def visible_with?(granted)
        (permissions_for({}) - granted).empty?
      end

      def definition
        schema = { type: 'object', properties: properties.empty? ? {} : properties, additionalProperties: false }
        schema[:required] = required unless required.empty?

        {
          name: name, title: title, description: description, inputSchema: schema,
          annotations: { title: title }.merge(annotations)
        }
      end

      # The arguments, checked against `rules`, with unknown keys dropped.
      # Raises ArgumentError with the reasons when any is invalid.
      def validate(arguments)
        errors = []
        values = {}
        rules.each do |key, rule|
          key = key.to_s
          value = arguments[key]
          if value.nil?
            errors << "The #{key} field is required." if rule[:required]
            next
          end

          cast = cast_argument(key, value, rule, errors)
          values[key] = cast unless cast.nil?
        end
        raise ArgumentError, errors.join(' ') if errors.any?

        values
      end

      protected

      # The ticket with this reference (ESC-1042) or id, if the agent may see
      # it. A ticket that does not exist and one the agent may not see get the
      # same answer, so a call cannot tell them apart.
      def find_ticket(reference, user)
        reference = reference.to_s.strip.delete_prefix('#')
        ticket = nil
        unless reference.empty?
          ticket = Escalated::Ticket.find_by(reference: reference)
          ticket ||= Escalated::Ticket.find_by(reference: reference.upcase) if reference.upcase != reference
          ticket ||= Escalated::Ticket.find_by(id: reference.to_i) if reference.match?(/\A\d+\z/)
        end

        unless ticket && Escalated::TicketAccess.allowed?(user, ticket) &&
               Escalated::TicketPolicy.new(user, ticket).show?
          raise ToolError, "Ticket #{reference} was not found, or you do not have access to it."
        end

        ticket
      end

      def authorize!(ability, ticket, user, message)
        raise ToolError, message unless Escalated::TicketPolicy.new(user, ticket).public_send(ability)
      end

      private

      # The value, cast, or nil after adding the reason it is invalid to errors.
      def cast_argument(key, value, rule, errors)
        cast, error = send(:"cast_#{rule[:type]}", key, value, rule)
        errors << error if error
        cast
      end

      def cast_string(key, value, rule)
        return [nil, "The #{key} field must be a string."] unless value.is_a?(String)
        return [nil, "The #{key} field is required."] if rule[:required] && value.strip.empty?
        if rule[:min] && value.length < rule[:min]
          return [nil, "The #{key} field must be at least #{rule[:min]} characters."]
        end
        if rule[:max] && value.length > rule[:max]
          return [nil, "The #{key} field must not be greater than #{rule[:max]} characters."]
        end
        return [nil, "The selected #{key} is invalid."] if rule[:in]&.exclude?(value)

        [value, nil]
      end

      def cast_boolean(key, value, _rule)
        return [true, nil] if [true, 1, '1', 'true'].include?(value)
        return [false, nil] if [false, 0, '0', 'false'].include?(value)

        [nil, "The #{key} field must be true or false."]
      end

      def cast_integer(key, value, rule)
        number = value.is_a?(Integer) ? value : Integer(value.to_s, 10, exception: false)
        return [nil, "The #{key} field must be an integer."] if number.nil? || value.is_a?(Float)
        unless (rule[:min].nil? || number >= rule[:min]) && (rule[:max].nil? || number <= rule[:max])
          return [nil, "The #{key} field must be between #{rule[:min]} and #{rule[:max]}."]
        end

        [number, nil]
      end
    end
  end
end
