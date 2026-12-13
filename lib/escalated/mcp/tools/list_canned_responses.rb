# frozen_string_literal: true

module Escalated
  module Mcp
    module Tools
      # The canned responses the agent may use: shared ones and their own.
      class ListCannedResponses < Tool
        LIMIT = 50

        def name = 'list_canned_responses'
        def title = 'List canned responses'

        def description
          'List the saved replies (canned responses) you can use, optionally matching a search term in the ' \
            "title or text. At most #{LIMIT} are returned."
        end

        def properties = { search: { type: 'string', description: 'Words to match in the title or text.' } }
        def rules = { search: { type: :string, max: 200 } }

        def handle(arguments, user)
          scope = Escalated::CannedResponse.for_user(user.id)
          search = arguments['search'].to_s.strip
          unless search.empty?
            pattern = "%#{Escalated::CannedResponse.sanitize_sql_like(search.downcase)}%"
            table = Escalated::CannedResponse.quoted_table_name
            scope = scope.where("LOWER(#{table}.title) LIKE :p OR LOWER(#{table}.body) LIKE :p", p: pattern)
          end

          results = scope.order(:title, :id).limit(LIMIT).map do |response|
            { id: response.id, title: response.title, body: TicketPresenter.text(response.body.to_s) }
          end

          { canned_responses: results, count: results.length }
        end
      end
    end
  end
end
