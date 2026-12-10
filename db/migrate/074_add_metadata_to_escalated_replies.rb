# frozen_string_literal: true

# Where a reply or note came from (docs/mcp.md): replies and notes written
# through the MCP server get { "source": "mcp" }. Null for every other reply.
class AddMetadataToEscalatedReplies < ActiveRecord::Migration[7.0]
  def change
    add_column Escalated.table_name('replies'), :metadata, :json
  end
end
