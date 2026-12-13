# frozen_string_literal: true

module Escalated
  module Mcp
    # Records where a reply or note came from (metadata.source) without
    # changing the driver contract that creates it.
    #
    #   ReplySource.tag('mcp') { TicketService.reply(...) }
    #
    # stamps the first reply created inside the block, before it is inserted,
    # so reply listeners already see it. Replies a listener creates in
    # reaction (a workflow's note, say) are not stamped. Per thread.
    module ReplySource
      KEY = :escalated_reply_source

      module_function

      def tag(source)
        previous = Thread.current[KEY]
        Thread.current[KEY] = source
        yield
      ensure
        Thread.current[KEY] = previous
      end

      # The pending source, once: the next reply created takes it.
      def take
        source = Thread.current[KEY]
        Thread.current[KEY] = nil
        source
      end
    end
  end
end
