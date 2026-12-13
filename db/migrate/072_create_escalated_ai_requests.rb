# frozen_string_literal: true

# AI assist usage log (docs/ai-assist.md): one row per request an agent makes.
# Metadata only unless the admin turns on `ai_log_content`, in which case the
# prompt and response are stored sealed. No foreign keys: a row outlives the
# ticket, the connection and the user it names.
class CreateEscalatedAiRequests < ActiveRecord::Migration[7.0]
  def change
    create_table Escalated.table_name('ai_requests') do |t|
      t.column :user_id, Escalated.user_id_type
      t.bigint :ticket_id
      t.bigint :ai_connection_id
      t.string :feature, limit: 32, null: false
      t.string :model, limit: 200
      t.integer :input_tokens
      t.integer :output_tokens
      t.integer :duration_ms
      t.string :status, limit: 16, null: false
      t.string :error, limit: 500
      t.text :prompt, size: :long
      t.text :response, size: :long
      t.timestamps
    end

    add_index Escalated.table_name('ai_requests'), :created_at, name: 'esc_ai_requests_created'
  end
end
