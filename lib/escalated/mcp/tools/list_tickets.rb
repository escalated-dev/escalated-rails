# frozen_string_literal: true

module Escalated
  module Mcp
    module Tools
      class ListTickets < Tool
        DEFAULT_LIMIT = 20
        MAX_LIMIT = 50

        def name = 'list_tickets'
        def title = 'List tickets'

        def description
          'List support tickets you can see, most recently active first. Filter by status, by tickets assigned ' \
            'to you, unassigned tickets, department or a search term. Snoozed tickets are left out. Returns ' \
            'summaries; call get_ticket for the conversation.'
        end

        def properties
          {
            status: {
              type: 'string', enum: Escalated::Ticket.statuses.keys, description: 'Only tickets with this status.'
            },
            assigned_to_me: { type: 'boolean', description: 'Only tickets assigned to you.' },
            unassigned: { type: 'boolean', description: 'Only tickets with no assignee.' },
            department: { type: 'string', description: 'Department name, slug or id.' },
            search: { type: 'string', description: 'Words to match in the subject, reference or requester.' },
            limit: {
              type: 'integer', minimum: 1, maximum: MAX_LIMIT,
              description: "How many tickets to return (default #{DEFAULT_LIMIT}, at most #{MAX_LIMIT})."
            }
          }
        end

        def rules
          {
            status: { type: :string, in: Escalated::Ticket.statuses.keys },
            assigned_to_me: { type: :boolean },
            unassigned: { type: :boolean },
            department: { type: :string, max: 255 },
            search: { type: :string, max: 255 },
            limit: { type: :integer, min: 1, max: MAX_LIMIT }
          }
        end

        def handle(arguments, user)
          limit = arguments.fetch('limit', DEFAULT_LIMIT)
          scope = Escalated::Ticket.not_snoozed
          scope = scope.where(status: arguments['status']) if arguments['status']
          scope = scope.assigned_to(user.id) if arguments['assigned_to_me']
          scope = scope.unassigned if arguments['unassigned']
          department = arguments['department'].to_s.strip
          scope = scope.where(department_id: department_id(department)) unless department.empty?
          search = arguments['search'].to_s.strip
          scope = scope.search(search) unless search.empty?

          total = scope.count
          tickets = scope.includes(:department, :tags, :requester, :assignee)
                         .order(updated_at: :desc, id: :desc).limit(limit).to_a
                         .map { |ticket| TicketPresenter.summary(ticket) }

          { tickets: tickets, count: tickets.length, total: total, has_more: total > tickets.length }
        end

        private

        def department_id(department)
          departments = Escalated::Department
          match = departments.where(name: department).or(departments.where(slug: department)).pick(:id)
          match ||= departments.find_by(id: department.to_i)&.id if department.match?(/\A\d+\z/)
          match ||= departments.where('LOWER(name) = ?', department.downcase).pick(:id)
          raise ToolError, "No department named \"#{department}\"." if match.nil?

          match
        end
      end
    end
  end
end
