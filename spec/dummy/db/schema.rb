# frozen_string_literal: true

ActiveRecord::Schema[7.1].define(version: 20_261_203_120_000) do
  create_table 'action_text_rich_texts', force: :cascade do |t|
    t.string 'name', null: false
    t.text 'body'
    t.string 'record_type', null: false
    t.bigint 'record_id', null: false
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index %w[record_type record_id name], name: 'index_action_text_rich_texts_uniqueness', unique: true
  end

  create_table 'active_storage_attachments', force: :cascade do |t|
    t.string 'name', null: false
    t.string 'record_type', null: false
    t.bigint 'record_id', null: false
    t.bigint 'blob_id', null: false
    t.datetime 'created_at', null: false
    t.index ['blob_id'], name: 'index_active_storage_attachments_on_blob_id'
    t.index %w[record_type record_id name blob_id], name: 'index_active_storage_attachments_uniqueness', unique: true
  end

  create_table 'active_storage_blobs', force: :cascade do |t|
    t.string 'key', null: false
    t.string 'filename', null: false
    t.string 'content_type'
    t.text 'metadata'
    t.string 'service_name', null: false
    t.bigint 'byte_size', null: false
    t.string 'checksum'
    t.datetime 'created_at', null: false
    t.index ['key'], name: 'index_active_storage_blobs_on_key', unique: true
  end

  create_table 'active_storage_variant_records', force: :cascade do |t|
    t.bigint 'blob_id', null: false
    t.string 'variation_digest', null: false
    t.index %w[blob_id variation_digest], name: 'index_active_storage_variant_records_uniqueness', unique: true
  end

  create_table 'chats', force: :cascade do |t|
    t.integer 'ruby_llm_model_id', null: false
    t.boolean 'cancelled', default: false, null: false
    t.string 'claim_token'
    t.datetime 'claimed_until'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index ['claimed_until'], name: 'index_chats_on_claimed_until', where: 'claim_token IS NOT NULL'
    t.index ['ruby_llm_model_id'], name: 'index_chats_on_ruby_llm_model_id'
  end

  create_table 'messages', force: :cascade do |t|
    t.integer 'chat_id', null: false
    t.string 'role', null: false
    t.text 'content'
    t.string 'model_id'
    t.string 'provider'
    t.text 'thinking_signature'
    t.text 'thinking_text'
    t.json 'content_raw'
    t.json 'citations'
    t.json 'server_tool_calls'
    t.json 'raw_content'
    t.json 'raw_reasoning'
    t.boolean 'cache_until_here', default: false, null: false
    t.string 'cache_ttl'
    t.string 'finish_reason'
    t.string 'phase'
    t.text 'continuation'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index ['chat_id'], name: 'index_messages_on_chat_id'
    t.index %w[provider model_id], name: 'index_messages_on_provider_and_model_id'
    t.index ['role'], name: 'index_messages_on_role'
  end

  create_table 'ruby_llm_chat_files', force: :cascade do |t|
    t.string 'chat_type', null: false
    t.integer 'chat_id', null: false
    t.string 'owner_type'
    t.integer 'owner_id'
    t.string 'path', null: false
    t.string 'content_type'
    t.bigint 'byte_size'
    t.string 'digest'
    t.text 'text'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.string 'read_digest'
    t.string 'source_blob_key'
    t.index %w[chat_type chat_id path], name: 'index_ruby_llm_chat_files_on_chat_type_and_chat_id_and_path'
    t.index %w[owner_type owner_id], name: 'index_ruby_llm_chat_files_on_owner_type_and_owner_id'
  end

  create_table 'ruby_llm_mcp_credentials', force: :cascade do |t|
    t.string 'owner_type'
    t.integer 'owner_id'
    t.string 'key', null: false
    t.text 'data'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index %w[owner_type owner_id], name: 'index_ruby_llm_mcp_credentials_on_owner'
    t.index ['key'], name: 'index_ruby_llm_mcp_credentials_on_key', unique: true
  end

  create_table 'ruby_llm_models', force: :cascade do |t|
    t.string 'model_id', null: false
    t.string 'name', null: false
    t.string 'provider', null: false
    t.string 'family'
    t.datetime 'model_created_at'
    t.integer 'context_window'
    t.integer 'max_output_tokens'
    t.date 'knowledge_cutoff'
    t.datetime 'unlisted_at'
    t.json 'modalities', default: {}
    t.json 'capabilities', default: []
    t.json 'pricing', default: {}
    t.json 'metadata', default: {}
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index ['family'], name: 'index_ruby_llm_models_on_family'
    t.index %w[provider model_id], name: 'index_ruby_llm_models_on_provider_and_model_id', unique: true
    t.index ['provider'], name: 'index_ruby_llm_models_on_provider'
  end

  create_table 'ruby_llm_provider_files', force: :cascade do |t|
    t.string 'blob_key', null: false
    t.string 'provider', null: false
    t.string 'account', null: false
    t.text 'file_id', null: false
    t.datetime 'expires_at'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index %w[blob_key provider account], name: 'index_ruby_llm_provider_files_uniqueness', unique: true
  end

  create_table 'ruby_llm_queued_messages', force: :cascade do |t|
    t.string 'chat_type', null: false
    t.integer 'chat_id', null: false
    t.string 'sender_type'
    t.integer 'sender_id'
    t.text 'content'
    t.boolean 'steer', default: true, null: false
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index %w[chat_type chat_id], name: 'index_ruby_llm_queued_messages_on_chat_type_and_chat_id'
    t.index %w[sender_type sender_id], name: 'index_ruby_llm_queued_messages_on_sender_type_and_sender_id'
  end

  create_table 'ruby_llm_tool_calls', force: :cascade do |t|
    t.string 'message_type', null: false
    t.integer 'message_id', null: false
    t.string 'result_type'
    t.integer 'result_id'
    t.string 'background_result_type'
    t.integer 'background_result_id'
    t.string 'tool_call_id', null: false
    t.string 'provider_call_id'
    t.string 'name', null: false
    t.string 'namespace'
    t.text 'thought_signature'
    t.string 'approval'
    t.boolean 'remote', default: false, null: false
    t.json 'arguments', default: {}
    t.json 'mcp_state'
    t.json 'mcp_result'
    t.datetime 'claimed_until'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index %w[message_type message_id], name: 'index_ruby_llm_tool_calls_on_message'
    t.index %w[result_type result_id], name: 'index_ruby_llm_tool_calls_on_result'
    t.index %w[background_result_type background_result_id], name: 'index_ruby_llm_tool_calls_on_background_result'
    t.index ['tool_call_id'], name: 'index_ruby_llm_tool_calls_on_tool_call_id', unique: true
  end

  create_table 'ruby_llm_usages', force: :cascade do |t|
    t.string 'chat_type'
    t.integer 'chat_id'
    t.string 'message_type'
    t.integer 'message_id'
    t.string 'operation', null: false
    t.string 'provider', null: false
    t.string 'model', null: false
    t.string 'status', null: false
    t.integer 'input_tokens'
    t.integer 'output_tokens'
    t.integer 'cache_read_tokens'
    t.integer 'cache_write_tokens'
    t.integer 'thinking_tokens'
    t.json 'server_tool_use'
    t.decimal 'input_cost', precision: 16, scale: 10
    t.decimal 'output_cost', precision: 16, scale: 10
    t.decimal 'cache_read_cost', precision: 16, scale: 10
    t.decimal 'cache_write_cost', precision: 16, scale: 10
    t.decimal 'thinking_cost', precision: 16, scale: 10
    t.decimal 'total_cost', precision: 16, scale: 10
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.string 'owner_type'
    t.integer 'owner_id'
    t.string 'workflow_id'
    t.string 'workflow_name'
    t.string 'workflow_step_id'
    t.string 'workflow_step_name'
    t.integer 'characters'
    t.decimal 'audio_seconds', precision: 16, scale: 6
    t.integer 'search_units'
    t.decimal 'characters_cost', precision: 16, scale: 10
    t.decimal 'audio_seconds_cost', precision: 16, scale: 10
    t.decimal 'search_units_cost', precision: 16, scale: 10
    t.index %w[chat_type chat_id], name: 'index_ruby_llm_usages_on_chat'
    t.index %w[message_type message_id], name: 'index_ruby_llm_usages_on_message'
    t.index %w[owner_type owner_id], name: 'index_ruby_llm_usages_on_owner'
    t.index ['status'], name: 'index_ruby_llm_usages_on_status'
    t.index ['workflow_id'], name: 'index_ruby_llm_usages_on_workflow_id'
  end

  create_table 'ruby_llm_batches', force: :cascade do |t|
    t.string 'provider_batch_id', null: false
    t.string 'provider', null: false
    t.string 'status', null: false
    t.string 'raw_status'
    t.boolean 'completed', default: false, null: false
    t.string 'chat_type'
    t.string 'batch_protocol'
    t.json 'chat_ids', default: []
    t.json 'request_counts'
    t.json 'reported_cost'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index %w[provider provider_batch_id], name: 'index_ruby_llm_batches_on_provider_and_id', unique: true
    t.index ['status'], name: 'index_ruby_llm_batches_on_status'
  end

  create_table 'document_chats', force: :cascade do |t|
    t.integer 'ruby_llm_model_id'
    t.boolean 'cancelled', default: false, null: false
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index ['ruby_llm_model_id'], name: 'index_document_chats_on_ruby_llm_model_id'
  end

  create_table 'document_messages', force: :cascade do |t|
    t.integer 'document_chat_id'
    t.string 'role'
    t.text 'content'
    t.json 'raw'
    t.string 'model_id'
    t.string 'provider'
    t.integer 'input_tokens'
    t.integer 'output_tokens'
    t.integer 'total_tokens'
    t.datetime 'created_at', null: false
    t.datetime 'updated_at', null: false
    t.index ['document_chat_id'], name: 'index_document_messages_on_document_chat_id'
  end

  add_foreign_key 'active_storage_attachments', 'active_storage_blobs', column: 'blob_id'
  add_foreign_key 'active_storage_variant_records', 'active_storage_blobs', column: 'blob_id'
  add_foreign_key 'chats', 'ruby_llm_models', column: 'ruby_llm_model_id'
  add_foreign_key 'document_chats', 'ruby_llm_models', column: 'ruby_llm_model_id'
  add_foreign_key 'messages', 'chats'
  add_foreign_key 'document_messages', 'document_chats'
end
