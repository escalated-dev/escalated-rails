# frozen_string_literal: true

module Escalated
  module Mcp
    module Tools
      # Published articles, found the way the agent panel's knowledge search
      # finds them.
      class SearchKnowledgeBase < Tool
        DEFAULT_LIMIT = 5
        MAX_LIMIT = 10

        def name = 'search_knowledge_base'
        def title = 'Search the knowledge base'

        def description
          "Search published knowledge base articles. Returns each match's title, public URL (when the help " \
            'center is public) and a short excerpt.'
        end

        def properties
          {
            query: { type: 'string', minLength: 2, description: 'Words to search for.' },
            limit: {
              type: 'integer', minimum: 1, maximum: MAX_LIMIT,
              description: "How many articles to return (default #{DEFAULT_LIMIT}, at most #{MAX_LIMIT})."
            }
          }
        end

        def required = %w[query]

        def rules
          {
            query: { type: :string, required: true, min: 2, max: 200 },
            limit: { type: :integer, min: 1, max: MAX_LIMIT }
          }
        end

        def permissions_for(_arguments) = %w[kb.view]

        def handle(arguments, _user)
          unless Escalated::EscalatedSetting.knowledge_base_enabled?
            raise ToolError, 'The knowledge base is turned off on this help desk.'
          end

          query = arguments['query']
          articles = Escalated::Article.published.search(query)
                                       .order(Escalated::Article.title_match_order(query))
                                       .order(updated_at: :desc, id: :desc)
                                       .limit(arguments.fetch('limit', DEFAULT_LIMIT))
          results = articles.map do |article|
            excerpt = TicketPresenter.text(article.body.to_s).gsub(/\s+/, ' ')
            excerpt = "#{excerpt[0, 300].rstrip}..." if excerpt.length > 300
            { id: article.id, title: article.title, url: TicketPresenter.article_url(article), excerpt: excerpt }
          end

          { articles: results, count: results.length }
        end
      end
    end
  end
end
