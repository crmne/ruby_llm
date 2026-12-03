# frozen_string_literal: true

class AddChatFileSourceBlobKey < ActiveRecord::Migration[7.1]
  def change
    add_column :ruby_llm_chat_files, :source_blob_key, :string
  end
end
