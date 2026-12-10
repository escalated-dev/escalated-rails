# frozen_string_literal: true

# What an API token is for (docs/mcp.md). Tokens an agent makes on the
# "Connect an AI assistant" page are kind `mcp` and work only on the MCP
# endpoint. Existing tokens keep a null kind and work as before.
class AddKindToEscalatedApiTokens < ActiveRecord::Migration[7.0]
  def change
    add_column Escalated.table_name('api_tokens'), :kind, :string, limit: 32
  end
end
