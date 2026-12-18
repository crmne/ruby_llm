# frozen_string_literal: true

require 'ripper'

module RubyLLM
  module Generators
    # Shared helpers for RubyLLM generators
    module GeneratorHelpers
      APPLICATION_MODEL_TYPES = %w[chat message].freeze
      APPLICATION_AGENT_PATH = 'app/agents/application_agent.rb'
      DEFAULT_MODEL_NAMES = {
        chat: 'Chat',
        message: 'Message'
      }.freeze

      def create_application_agent
        return if application_agent?

        create_file APPLICATION_AGENT_PATH, <<~RUBY
          class ApplicationAgent < RubyLLM::Agent
            chat_class #{chat_model_name}
          end
        RUBY
      end

      def application_agent?
        File.exist?(File.join(destination_root, APPLICATION_AGENT_PATH))
      end

      # Removes the broadcasting code and attachment declaration earlier
      # versions wrote into the message model, which acts_as_message now
      # provides, and explains what to do with broadcasting code RubyLLM
      # did not write.
      def remove_generated_message_code
        return unless behavior == :invoke

        path = "app/models/#{message_model_name.underscore}.rb"
        model = File.join(destination_root, path)
        return unless File.exist?(model)

        source = File.read(model)
        (generated_broadcasting_blocks + ["  has_many_attached :attachments\n"]).each do |code|
          gsub_file(path, code, '') if source.include?(code)
        end
        explain_own_broadcasting(File.read(model))
        generated_broadcasting_blocks.any? { |block| source.include?(block) }
      end

      # Turns on Configuration#broadcast_messages in the RubyLLM initializer.
      def enable_message_broadcasting
        configure_initializer(:broadcast_messages, 'true')
      end

      # Sets +setting+ to +value+ at the end of the initializer's
      # RubyLLM.configure block, unless the initializer already sets it.
      def configure_initializer(setting, value)
        path = 'config/initializers/ruby_llm.rb'
        initializer = File.join(destination_root, path)
        source = File.exist?(initializer) ? File.read(initializer) : ''
        block = configure_block(source)
        return say("Add config.#{setting} = #{value} to your RubyLLM configuration", :yellow) unless block

        indent, name = block.captures
        return if block[0].match?(/^\s*#{name}\.#{setting}\s*=/)
        return if source.match?(/^\s*RubyLLM\.config\.#{setting}\s*=/)

        inject_into_file path, "#{indent}  #{name}.#{setting} = #{value}\n", after: block[0]
      end

      # The RubyLLM.configure block up to its closing +end+, or +nil+ unless
      # Ruby reads both lines as code and that +end+ as the one closing the
      # block. Lines inside a heredoc can look like either.
      def configure_block(source)
        block = source.match(/^( *)RubyLLM\.configure do \|(\w+)\|\n.*?(?=^\1end\b)/m)
        return unless block

        tokens = Ripper.lex(source).to_h { |at, type| [at, type] }
        column = block[1].length
        opening = [source[0...block.begin(0)].count("\n") + 1, column]
        closing = [source[0...block.end(0)].count("\n") + 1, column]
        return unless tokens[opening] == :on_const && tokens[closing] == :on_kw

        block if Ripper.sexp("#{block[0]}#{block[1]}end\n")
      end

      def explain_own_broadcasting(source)
        return unless source.match?(/\b(?:broadcast_\w+_to|broadcasts_to|broadcasts_refreshes|broadcast_append_chunk)/)
        return if source.include?('broadcasts: false')

        say "#{message_model_name} broadcasts with Turbo itself: remove that code, or write acts_as_message " \
            'broadcasts: false', :yellow
      end

      # The broadcasting blocks earlier versions of ruby_llm:chat_ui wrote:
      # releases 1.14 through 2.1, and the numbered-chunk block before
      # acts_as_message broadcast.
      def generated_broadcasting_blocks
        message = message_variable_name
        chat = chat_variable_name
        association = chat_table_name.singularize
        stream = %("#{chat}_\#{#{association}_id}")
        [<<-RELEASED, <<-NUMBERED]

  broadcasts_to ->(#{message}) { "#{chat}_\#{#{message}.#{association}_id}" }, inserts_by: :append

  def broadcast_append_chunk(content)
    broadcast_append_to #{stream},
      target: "#{message}_\#{id}_content",
      content: ERB::Util.html_escape(content.to_s)
  end
        RELEASED

  after_create_commit -> { broadcast_append_to #{stream} if role.to_s == "assistant" && content.blank? }
  after_update_commit -> { broadcast_replace_to #{stream} }
  after_destroy_commit -> { broadcast_remove_to #{stream} }
  after_commit -> { broadcast_refresh_to #{stream} }

  def broadcast_append_chunk(content, sequence)
    broadcast_append_to #{stream},
      target: "#{message}_\#{id}_stream",
      content: %(<span data-seq="\#{sequence}">\#{ERB::Util.html_escape(content)}</span>)
  end
        NUMBERED
      end

      def parse_model_mappings(allowed_types: APPLICATION_MODEL_TYPES, defaults: DEFAULT_MODEL_NAMES)
        @model_names = defaults.dup
        @explicit_model_mappings = []

        model_mappings.each do |mapping|
          key, value = mapping.split(':', 2)
          validate_model_mapping!(mapping, key, value, allowed_types)
          raise Thor::Error, "Duplicate model mapping: #{key}" if @explicit_model_mappings.include?(key.to_sym)

          @explicit_model_mappings << key.to_sym
          @model_names[key.to_sym] = value.classify
        end

        @model_names
      end

      def validate_model_mapping!(mapping, key, value, allowed_types)
        return if allowed_types.include?(key) && value.present?

        expected = allowed_types.map { |type| "#{type}:ModelName" }.join(', ')
        raise Thor::Error, "Invalid model mapping #{mapping.inspect}. Expected one of: #{expected}"
      end

      %i[chat message].each do |type|
        define_method("#{type}_model_name") do
          @model_names ||= parse_model_mappings
          @model_names[type]
        end

        define_method("#{type}_table_name") do
          table_name_for(send("#{type}_model_name"))
        end

        define_method("#{type}_variable_name") do
          variable_name_for(send("#{type}_model_name"))
        end
      end

      # Models remain a UI resource even though RubyLLM owns their persistence.
      # Keep that resource beside a namespaced chat without implying that the
      # application has a corresponding ActiveRecord model.
      def model_model_name
        return 'Model' unless chat_model_name.include?('::')

        "#{chat_model_name.deconstantize}::Model"
      end

      # Routes, view paths and DOM ids for the models UI. Deliberately not a
      # table name: models live in ruby_llm_models whatever the app calls this
      # resource, and they are reached through the :model association.
      def model_resource_name = table_name_for(model_model_name)
      def model_variable_name = variable_name_for(model_model_name)

      def usage_operations_sql = sql_string_list(::RubyLLM::Accounting::Usage::Entry::OPERATIONS)
      def usage_statuses_sql = sql_string_list(::RubyLLM::Accounting::Usage::Entry::STATUSES)
      def tool_call_variable_name = 'tool_call'

      def chat_controller_class_name
        controller_class_name_for(chat_model_name)
      end

      def message_controller_class_name
        controller_class_name_for(message_model_name)
      end

      def model_controller_class_name
        controller_class_name_for(model_model_name)
      end

      def chat_job_class_name
        "#{chat_variable_name.camelize}ResponseJob"
      end

      def acts_as_chat_declaration
        params = []

        add_association_params(params, :messages, message_table_name, message_model_name,
                               owner_table: chat_table_name, owner_model_name: chat_model_name, plural: true)
        "acts_as_chat#{" #{params.join(', ')}" if params.any?}"
      end

      def acts_as_message_declaration
        params = []

        add_association_params(params, :chat, chat_table_name, chat_model_name,
                               owner_table: message_table_name, owner_model_name: message_model_name)
        "acts_as_message#{" #{params.join(', ')}" if params.any?}"
      end

      def create_namespace_modules
        namespaces = []

        [chat_model_name, message_model_name].each do |model_name|
          if model_name.include?('::')
            namespace = model_name.deconstantize
            namespaces << namespace unless namespaces.include?(namespace)
          end
        end

        namespaces.each do |namespace|
          module_path = "app/models/#{namespace.underscore}.rb"
          next if File.exist?(File.join(destination_root, module_path))

          create_file module_path do
            <<~RUBY
              module #{namespace}
                def self.table_name_prefix
                  "#{namespace.underscore.tr('/', '_')}_"
                end
              end
            RUBY
          end
        end
      end

      def migration_version
        "[#{Rails::VERSION::MAJOR}.#{Rails::VERSION::MINOR}]"
      end

      # Rack 3.1 renamed the 422 symbol and Rails mirrors the rename from 7.2 on.
      def unprocessable_content_status
        constants = ::ActionDispatch::Constants
        return :unprocessable_entity unless constants.const_defined?(:UNPROCESSABLE_CONTENT)

        constants::UNPROCESSABLE_CONTENT
      end

      def reference_type
        application = Rails.application if Rails.respond_to?(:application)
        return :bigint unless application

        application.config.generators.options.dig(:active_record, :primary_key_type) || :bigint
      end

      def create_migration_class_name(table_name)
        "create_#{table_name}".camelize
      end

      def postgresql?
        adapter_built_on?('ActiveRecord::ConnectionAdapters::PostgreSQLAdapter', /postg/)
      end

      def mysql?
        adapter_built_on?('ActiveRecord::ConnectionAdapters::AbstractMysqlAdapter', /mysql|trilogy/)
      end

      def table_exists?(table_name)
        ::ActiveRecord::Base.connection.table_exists?(table_name)
      rescue StandardError
        false
      end

      def ui_variant
        @ui_variant ||= case options[:ui]
                        when 'tailwind'
                          :tailwind
                        when 'auto'
                          tailwind_available? ? :tailwind : :scaffold
                        else
                          :scaffold
                        end
      end

      def ui_template(template_path)
        return template_path unless ui_variant == :tailwind

        # Keep Tailwind templates as a separate set so we can mirror Rails/Tailwind
        # scaffold conventions without complicating scaffold templates.
        tailwind_template = "tailwind/#{template_path}"
        File.exist?(File.join(self.class.source_root, "#{tailwind_template}.tt")) ? tailwind_template : template_path
      end

      def tailwind_available?
        Rails.root.join('app/assets/tailwind/application.css').exist? ||
          Rails.root.join('config/tailwind.config.js').exist? ||
          gem_in_bundle?('tailwindcss-rails') ||
          gem_in_bundle?('cssbundling-rails')
      end

      def gem_in_bundle?(gem_name)
        gemfile_path = Rails.root.join('Gemfile')
        lockfile_path = Rails.root.join('Gemfile.lock')

        [gemfile_path, lockfile_path].any? do |path|
          path.exist? && path.read.include?(gem_name)
        end
      end

      module ClassMethods # :nodoc:
        def start(given_args = ARGV, config = {})
          super(GeneratorHelpers.reorder_arguments(given_args, class_options), config)
        end
      end

      def self.included(base)
        base.extend(ClassMethods)
      end

      def self.reorder_arguments(args, options)
        mappings = []
        switches = []
        index = 0

        while index < args.length
          argument = args[index]
          return mappings + switches + args[index..] if argument == '--'

          unless argument.is_a?(String) && argument.start_with?('-')
            mappings << argument
            index += 1
            next
          end

          switches << argument
          index += 1
          next if argument.include?('=')

          value = args[index]
          next unless takes_value?(options, argument, value)

          switches << value
          index += 1
        end

        mappings + switches
      end

      def self.takes_value?(options, argument, value)
        return false if value.nil? || value.to_s.start_with?('-')

        option = option_for(options, argument)
        return false unless option
        return %w[true TRUE t T false FALSE f F].include?(value) if option.type == :boolean

        !argument.tr('_', '-').match?(/\A--(?:no|skip)-/)
      end

      def self.option_for(options, argument)
        return option_for(options, "-#{argument[-1]}") if argument.match?(/\A-[a-z]{2,}\z/i)

        name = argument.sub(/\A--?/, '').tr('-', '_')
        options[name.to_sym] || options[name] ||
          options.values.find { |candidate| candidate.aliases.include?(argument) } ||
          options[name.sub(/\A(?:no|skip)_/, '').to_sym] || options[name.sub(/\A(?:no|skip)_/, '')]
      end

      private

      # Compares class names because referencing an adapter constant loads
      # its database driver, which the application may not have installed.
      # Rails 7.1 connects to find the class, so a database that does not
      # exist yet is recognized by the configured adapter's name instead.
      def adapter_built_on?(adapter_class_name, name_pattern)
        ::ActiveRecord::Base.connection.class.ancestors.any? { |ancestor| ancestor.name == adapter_class_name }
      rescue StandardError
        name_pattern.match?(configured_adapter)
      end

      def configured_adapter
        ::ActiveRecord::Base.connection_db_config.adapter
      rescue StandardError
        nil
      end

      def add_association_params(params, default_assoc, table_name, model_name,
                                 owner_table:, owner_model_name:, plural: false)
        assoc = plural ? table_name.to_sym : table_name.singularize.to_sym
        collection_association = collection_association?(default_assoc, plural)
        foreign_key = inferred_foreign_key(table_name, owner_table, collection_association)
        default_foreign_key = default_inferred_foreign_key(assoc, owner_model_name, collection_association)

        params << "#{default_assoc}: :#{assoc}" if assoc != default_assoc
        params << "#{default_assoc.to_s.singularize}_class: '#{model_name}'" if model_name != assoc.to_s.classify
        params << "#{default_assoc}_foreign_key: :#{foreign_key}" if foreign_key != default_foreign_key
      end

      def collection_association?(default_assoc, plural)
        plural || default_assoc.to_s.pluralize == default_assoc.to_s
      end

      def inferred_foreign_key(table_name, owner_table, collection_association)
        return "#{table_name.singularize}_id" unless collection_association

        "#{owner_table.singularize}_id"
      end

      # Rails default inference:
      # belongs_to :assoc    -> assoc_id
      # has_many/has_one     -> owner demodulized model name + _id
      def default_inferred_foreign_key(association_name, owner_model_name, collection_association)
        return "#{association_name}_id" unless collection_association

        "#{owner_model_name.demodulize.underscore}_id"
      end

      def sql_string_list(values)
        values.map { |value| "'#{value}'" }.join(', ')
      end

      # Convert namespaced model names to proper table names
      # e.g., "Assistant::Chat" -> "assistant_chats" (not "assistant/chats")
      def table_name_for(model_name)
        model_name.underscore.pluralize.tr('/', '_')
      end

      # Convert model name to instance variable name
      # e.g., "LLM::Chat" -> "llm_chat" (not "llm/chat")
      def variable_name_for(model_name)
        model_name.underscore.tr('/', '_')
      end

      # Convert model name to controller class name
      # For namespaced models, use Rails convention: "Llm::Chat" -> "Llm::ChatsController"
      # For regular models: "Chat" -> "ChatsController"
      def controller_class_name_for(model_name)
        if model_name.include?('::')
          parts = model_name.split('::')
          namespace = parts[0..-2].join('::')
          resource = parts.last.pluralize
          "#{namespace}::#{resource}Controller"
        else
          "#{model_name.pluralize}Controller"
        end
      end
    end
  end
end
