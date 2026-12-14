# frozen_string_literal: true

class CreateEscalatedExtensionCodes < ActiveRecord::Migration[7.0]
  def change
    add_column Escalated.table_name('api_tokens'), :extension_id, :string, limit: 32
    create_table Escalated.table_name('extension_codes') do |t|
      t.string :digest, null: false, limit: 64, index: { unique: true }
      t.string :user_id, null: false
      t.string :challenge, null: false, limit: 43
      t.string :redirect_uri, null: false
      t.string :extension_id, null: false, limit: 32
      t.string :client_name, null: false, limit: 64
      t.datetime :expires_at, null: false, index: true
      t.boolean :used, null: false, default: false
      t.bigint :issued_token_id
    end
  end
end
