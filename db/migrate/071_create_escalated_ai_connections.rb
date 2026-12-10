# frozen_string_literal: true

# AI assist provider connections (docs/ai-assist.md). An admin adds one or
# more; the API key is sealed with the host's secret_key_base
# (Escalated::Support::SealedValue) and never sent to the browser. Additive:
# nothing reads this table while AI assist is off.
class CreateEscalatedAiConnections < ActiveRecord::Migration[7.0]
  def change
    create_table Escalated.table_name('ai_connections') do |t|
      t.string :name, limit: 100, null: false
      t.string :driver, limit: 32, null: false
      t.string :base_url, limit: 500, null: false
      # Sealed ciphertext, so longer than any provider key.
      t.text :api_key
      t.string :model, limit: 200, null: false
      t.boolean :is_active, default: true, null: false
      t.timestamps
    end
  end
end
