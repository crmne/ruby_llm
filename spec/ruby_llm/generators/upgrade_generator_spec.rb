# frozen_string_literal: true

require 'rails_helper'
require 'generators/ruby_llm/upgrade/upgrade_generator'

RSpec.describe RubyLLM::Generators::UpgradeGenerator, :generator do
  let(:destination) { Dir.mktmpdir('ruby_llm_upgrade') }
  let(:connection) { ActiveRecord::Base.connection }

  after { FileUtils.remove_entry(destination) }

  def migration_class
    described_class.new([], {}, destination_root: destination, shell: Thor::Shell::Basic.new).create_migration_file
    path = Dir.glob(File.join(destination, 'db/migrate/*_upgrade_ruby_llm_to_2_3.rb')).first
    namespace = Module.new
    namespace.module_eval(File.read(path), path)
    namespace.const_get(File.basename(path, '.rb').sub(/\A\d+_/, '').camelize, false)
  end

  it 'adds the background result tool calls keep to a schema without it' do
    upgrade = migration_class

    ActiveRecord::Base.transaction do
      connection.remove_reference(:ruby_llm_tool_calls, :background_result, polymorphic: true)

      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      expect(connection.column_exists?(:ruby_llm_tool_calls, :background_result_id)).to be(true)
      expect(connection.column_exists?(:ruby_llm_tool_calls, :background_result_type, :string)).to be(true)
      index = %i[background_result_type background_result_id]
      expect(connection.index_exists?(:ruby_llm_tool_calls, index)).to be(true)
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::ToolCall.reset_column_information
  end

  it 'removes what it added when rolled back, and leaves what 2.2 added' do
    upgrade = migration_class

    ActiveRecord::Base.transaction do
      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:down) }

      expect(connection.column_exists?(:ruby_llm_tool_calls, :background_result_id)).to be(false)
      expect(connection.column_exists?(:ruby_llm_tool_calls, :background_result_type)).to be(false)
      expect(connection.column_exists?(:ruby_llm_chat_files, :source_blob_key)).to be(false)
      expect(connection.column_exists?(:ruby_llm_chat_files, :read_digest)).to be(true)
      expect(connection.column_exists?(:ruby_llm_tool_calls, :provider_call_id)).to be(true)
      expect(connection.column_exists?(:chats, :claim_token)).to be(true)
      expect(connection.table_exists?(:ruby_llm_queued_messages)).to be(true)
      raise ActiveRecord::Rollback
    end
  ensure
    [RubyLLM::ActiveRecord::ToolCall, RubyLLM::ActiveRecord::ChatFile].each(&:reset_column_information)
  end

  it 'adds the source blob key to a chat files table made before it' do
    upgrade = migration_class

    ActiveRecord::Base.transaction do
      connection.remove_column(:ruby_llm_chat_files, :source_blob_key)

      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      expect(connection.column_exists?(:ruby_llm_chat_files, :source_blob_key, :string)).to be(true)
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::ChatFile.reset_column_information
  end

  it 'lets the usage operation check of a 2.2 schema take compositions, searches, and fetches' do
    upgrade = migration_class
    earlier = (RubyLLM::Accounting::Usage::Entry::OPERATIONS - %i[composition search fetch])
              .map { |operation| "'#{operation}'" }

    ActiveRecord::Base.transaction do
      connection.execute('DELETE FROM ruby_llm_usages')
      connection.add_check_constraint(:ruby_llm_usages, "operation IN (#{earlier.join(', ')})", name: 'operations')

      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      checks = connection.check_constraints(:ruby_llm_usages)
      expect(checks.map(&:name)).not_to include('operations')
      accepted = checks.select do |check|
        %w[composition search fetch].all? { |operation| check.expression.include?("'#{operation}'") }
      end
      expect(accepted.size).to eq(1)
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::Usage.reset_column_information
  end

  it 'lets a check that already takes compositions take searches and fetches' do
    upgrade = migration_class
    earlier = (RubyLLM::Accounting::Usage::Entry::OPERATIONS - %i[search fetch]).map { |operation| "'#{operation}'" }

    ActiveRecord::Base.transaction do
      connection.execute('DELETE FROM ruby_llm_usages')
      connection.add_check_constraint(:ruby_llm_usages, "operation IN (#{earlier.join(', ')})", name: 'operations')

      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      checks = connection.check_constraints(:ruby_llm_usages)
      expect(checks.map(&:name)).not_to include('operations')
      expect(checks.count { |check| check.expression.include?("'search'") && check.expression.include?("'fetch'") })
        .to eq(1)
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::Usage.reset_column_information
  end

  it 'leaves a usage check the application wrote itself' do
    upgrade = migration_class
    own_rule = "operation <> 'chat' OR owner_id IS NOT NULL"

    ActiveRecord::Base.transaction do
      connection.execute('DELETE FROM ruby_llm_usages')
      connection.add_check_constraint(:ruby_llm_usages, own_rule, name: 'own_rule')

      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      checks = connection.check_constraints(:ruby_llm_usages)
      expect(checks.map(&:name)).to contain_exactly('own_rule')
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::Usage.reset_column_information
  end

  # What PostgreSQL 18 and MySQL 9 print for a real install, and for an
  # application's own check, read from running databases.
  it 'recognizes the install list as each database prints it' do
    upgrade = migration_class.new

    [
      "operation IN ('chat', 'embedding')",
      "operation::text = ANY (ARRAY['chat'::text, 'embedding'::text, 'moderation'::text])",
      "`operation` in (_utf8mb4'chat',_utf8mb4'embedding',_utf8mb4'moderation')",
      "((operation)::text = ANY (ARRAY['chat'::text, 'embedding'::text]))"
    ].each { |expression| expect(upgrade.send(:operation_list?, expression)).to be(true) }
  end

  it 'leaves everything but the install list as each database prints it' do
    upgrade = migration_class.new

    [
      "operation::text <> 'chat'::text OR owner_id IS NOT NULL",
      "(`operation` <> _utf8mb4'chat') or (`owner_id` is not null)",
      "operation::text = 'chat'::text OR operation::text = 'embedding'::text",
      "(`operation` = _utf8mb4'chat') or (`operation` = _utf8mb4'embedding')",
      "operation::text <> 'code_execution'::text",
      "operation::text <> ALL (ARRAY['chat'::character varying, 'embedding'::character varying]::text[])",
      "`operation` not in (_utf8mb4'chat',_utf8mb4'embedding')",
      "operation NOT IN ('chat', 'embedding')",
      "CASE WHEN operation IN ('chat', 'embedding') THEN owner_id IS NOT NULL ELSE TRUE END",
      " CASE WHEN operation::text = ANY (ARRAY['chat'::character varying, 'embedding'::character varying]::text[]) " \
      'THEN owner_id IS NOT NULL ELSE true END',
      "status::text = ANY (ARRAY['pending'::text, 'succeeded'::text, 'failed'::text, 'cancelled'::text])",
      "`status` in (_utf8mb4'pending',_utf8mb4'succeeded',_utf8mb4'failed',_utf8mb4'cancelled')",
      "operation IN ('chat', 'custom_thing')"
    ].each { |expression| expect(upgrade.send(:operation_list?, expression)).to be(false) }
  end

  it 'says what to do when a check it cannot change still refuses the new operations' do
    upgrade = migration_class.new
    said = []
    allow(upgrade).to receive(:say) { |message, *| said << message }

    ActiveRecord::Base.transaction do
      connection.execute('DELETE FROM ruby_llm_usages')
      connection.add_check_constraint(:ruby_llm_usages, "operation = 'chat' OR operation = 'image'", name: 'own_list')

      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      expect(connection.check_constraints(:ruby_llm_usages).map(&:name)).to include('own_list')
      raise ActiveRecord::Rollback
    end

    expect(said.join).to include("refuses 'composition', 'search', and 'fetch'")
      .and include('own_list').and include('"Searches and Fetches Write Usage Rows" in the upgrading guide')
  ensure
    RubyLLM::ActiveRecord::Usage.reset_column_information
  end

  it 'says nothing, and leaves no row, when the table accepts the new operations' do
    upgrade = migration_class.new
    said = []
    allow(upgrade).to receive(:say) { |message, *| said << message }

    ActiveRecord::Base.transaction do
      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      expect(connection.select_value("SELECT COUNT(*) FROM ruby_llm_usages WHERE model = 'upgrade check'")).to eq(0)
      raise ActiveRecord::Rollback
    end

    expect(said.join).not_to include('refuses')
  ensure
    RubyLLM::ActiveRecord::Usage.reset_column_information
  end

  it 'adds no usage operation check to a table without one' do
    upgrade = migration_class

    ActiveRecord::Base.transaction do
      ActiveRecord::Migration.suppress_messages { upgrade.migrate(:up) }

      expect(connection.check_constraints(:ruby_llm_usages).select { |check| check.expression.include?('operation') })
        .to be_empty
      raise ActiveRecord::Rollback
    end
  ensure
    RubyLLM::ActiveRecord::Usage.reset_column_information
  end

  it "types the background result reference like the application's primary keys" do
    generator = described_class.new([], {}, destination_root: destination, shell: Thor::Shell::Basic.new)
    allow(generator).to receive(:reference_type).and_return(:uuid)
    generator.create_migration_file
    migration = File.read(Dir.glob(File.join(destination, 'db/migrate/*_upgrade_ruby_llm_to_2_3.rb')).sole)

    expect(migration)
      .to include('add_reference :ruby_llm_tool_calls, :background_result, polymorphic: true, type: :uuid')
  end

  it 'changes only RubyLLM tables, whatever the chat and message models are called' do
    described_class.new([], {}, destination_root: destination, shell: Thor::Shell::Basic.new).create_migration_file
    migration = File.read(Dir.glob(File.join(destination, 'db/migrate/*_upgrade_ruby_llm_to_2_3.rb')).sole)

    expect(migration.scan(/(?:add|remove)_\w+ :(\w+)/).flatten.uniq)
      .to contain_exactly('ruby_llm_tool_calls', 'ruby_llm_chat_files', 'ruby_llm_usages')
  end

  it 'leaves an up-to-date schema alone' do
    expect { ActiveRecord::Migration.suppress_messages { migration_class.migrate(:up) } }.not_to raise_error
  end

  it 'ends with the one command to run next, and no guide' do
    shell = Thor::Shell::Basic.new
    allow(shell).to receive(:say)

    described_class.new([], {}, destination_root: destination, shell:).show_next_step

    expect(shell).to have_received(:say).once.with("\nRun bin/rails db:migrate")
  end
end
