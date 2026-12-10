# frozen_string_literal: true

require 'cgi'

module Escalated
  module Ai
    # The ticket text an AI assist prompt carries (docs/ai-assist.md).
    #
    # Subject, status, priority, department, requester name (email only when
    # the admin allows it), the public conversation oldest first, internal notes
    # only when the admin allows them, and for suggest-reply up to three
    # matching published knowledge base articles. The oldest messages are
    # dropped first to stay under `config.ai[:max_context_characters]`.
    module TicketContext
      MAX_ARTICLES = 3
      ARTICLE_CHARACTERS = 1500

      module_function

      def build(ticket, with_knowledge_base: false)
        limit = Settings.max_context_characters

        header = header(ticket)
        articles = with_knowledge_base ? articles(ticket) : ''
        budget = limit - header.length - articles.length

        messages = messages(ticket)
        dropped = 0

        # Drop the oldest messages until the rest fit; the newest one always
        # stays, cut down if it alone is too long.
        while messages.length > 1 && length(messages) > budget
          messages.shift
          dropped += 1
        end
        messages[0] = limit_text(messages[0], [500, budget].max, ' [cut]') if messages.any? && length(messages) > budget

        conversation = +"Conversation, oldest first:\n"
        conversation << "(#{dropped} earlier message(s) left out for length.)\n" if dropped.positive?
        conversation << (messages.empty? ? "(no messages)\n" : messages.join("\n"))

        "#{header}\n#{conversation}#{"\n#{articles}" unless articles.empty?}".strip
      end

      def header(ticket)
        lines = [
          "Subject: #{plain(ticket.subject.to_s)}",
          "Status: #{value(ticket.status)}",
          "Priority: #{value(ticket.priority)}",
          "Department: #{ticket.department&.name || 'none'}",
          "Customer: #{plain(ticket.requester_name.to_s)}"
        ]
        email = ticket.requester_email.to_s
        lines << "Customer email: #{email}" if Settings.get('ai_include_customer_email') && !email.empty?

        "#{lines.join("\n")}\n"
      end

      def messages(ticket)
        entries = []
        if ticket.description.to_s.strip != ''
          entries << [ticket.created_at, "Customer (#{plain(ticket.requester_name.to_s)})", ticket.description.to_s]
        end

        replies = ticket.replies.includes(:author)
        replies = replies.where(is_internal: false) unless Settings.get('ai_include_internal_notes')
        replies.order(:created_at, :id).each do |reply|
          entries << [reply.created_at, author(ticket, reply), reply.body.to_s]
        end

        entries.filter_map do |at, who, body|
          text = plain(body)
          next if text.empty?

          "[#{at&.strftime('%Y-%m-%d %H:%M')}] #{who}:\n#{text}\n"
        end
      end

      def author(ticket, reply)
        customer = Escalated::Services::TicketReads.customer_side?(reply)
        name = if reply.author
                 display_name(reply.author, customer ? ticket.requester_name : 'Agent')
               else
                 customer ? ticket.requester_name : 'System'
               end

        return "Internal note by agent (#{plain(name.to_s)}), not visible to the customer" if reply.is_internal

        "#{customer ? 'Customer' : 'Agent'} (#{plain(name.to_s)})"
      end

      def articles(ticket)
        return '' unless Settings.get('ai_knowledge_base') && Escalated::EscalatedSetting.knowledge_base_enabled?

        words = ticket.subject.to_s.downcase.split(/[^\p{L}\p{N}]+/)
                      .select { |word| word.length >= 4 }
                      .uniq
                      .sort_by.with_index { |word, index| [-word.length, index] }
                      .first(5)
        return '' if words.empty?

        scope = Escalated::Article.published
        matches = words.map { |word| Escalated::Article.search_text(word) }.reduce { |all, one| all.or(one) }
        articles = scope.merge(matches)
                        .order(Escalated::Article.title_match_order(words.first))
                        .order(updated_at: :desc, id: :desc)
                        .limit(MAX_ARTICLES)
                        .to_a
        return '' if articles.empty?

        text = +"Knowledge base articles that may help:\n"
        articles.each do |article|
          text << "\nTitle: #{plain(article.title.to_s)}\n"
          link = article_url(article)
          text << "Link: #{link}\n" if link
          text << "#{limit_text(plain(article.body.to_s), ARTICLE_CHARACTERS, ' [cut]')}\n"
        end
        text
      end

      # The customer-facing article page, absolute when `app_url` is set.
      def article_url(article)
        return nil unless Escalated.configuration.ui_enabled?

        script_name = Escalated::Support::EmbedConfig.enabled? ? '' : "/#{Escalated.configuration.route_prefix}"
        path = Escalated::Engine.routes.url_helpers.customer_kb_article_path(article.slug, script_name: script_name)
        base = Escalated.configuration.app_url.to_s.sub(%r{/+\z}, '')
        "#{base}#{path}"
      rescue NoMethodError, ActionController::UrlGenerationError
        nil
      end

      def length(messages)
        messages.sum(&:length) + messages.length
      end

      # HTML to plain text: block ends become line breaks, tags go, entities
      # are decoded, runs of blank lines collapse.
      def plain(html)
        text = html.to_s.gsub(%r{<\s*br\s*/?>}i, "\n")
        text = text.gsub(%r{</\s*(p|div|li|h[1-6]|blockquote|tr)\s*>}i, "\n")
        text = CGI.unescapeHTML(text.gsub(/<[^>]*>/, ''))
        text = text.gsub(/[ \t]+/, ' ')
        text = text.gsub(/ *\n */, "\n")
        text = text.gsub(/\n{3,}/, "\n\n")
        text.strip
      end

      # Cut to `limit` characters and append `ending`, like Laravel's Str::limit.
      def limit_text(text, limit, ending)
        return text if text.length <= limit

        "#{text[0, limit].rstrip}#{ending}"
      end

      def display_name(user, fallback)
        name = user.respond_to?(:name) ? user.name.to_s : ''
        name = user.email.to_s if name.strip.empty? && user.respond_to?(:email)
        name.strip.empty? ? fallback.to_s : name
      end

      def value(value)
        (value.nil? ? 'none' : value.to_s).tr('_', ' ')
      end
    end
  end
end
