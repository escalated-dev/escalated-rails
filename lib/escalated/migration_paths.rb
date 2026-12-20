# frozen_string_literal: true

module Escalated
  # Decides which Escalated migration files a migration context lists.
  #
  # A host either runs Escalated's migrations from the engine, whose db/migrate
  # the engine adds to the host's paths, or copies them with
  # `bin/rails escalated:install:migrations` (the install generator does this).
  # A copy keeps the class name but gets a new version, so listing a copy and
  # its original makes db:migrate stop with DuplicateMigrationNameError, and
  # dropping the engine path instead hides every migration a later release adds.
  #
  # So each migration is listed once:
  #
  # - the host's copy, unless only the engine's original has been run (a host
  #   that migrated from the engine and copied afterwards);
  # - the engine's original when nothing is copied, so a later release's
  #   migrations are pending without copying again.
  #
  # The database whose migration path holds the copies (Escalated on its own
  # database, docs/operations.md) also gets the engine's uncopied migrations,
  # and the other databases stop listing them.
  module MigrationPaths
    module_function

    def engine_paths
      Escalated::Engine.paths['db/migrate'].existent.map { |dir| File.expand_path(dir) }
    end

    # files: what ActiveRecord found under migrations_paths.
    # applied_versions: a callable, so the database is read only when a copy
    # and an original share a name.
    def select(files, migrations_paths, applied_versions)
      engine_dirs = engine_paths
      originals = engine_files(engine_dirs)
      return files if originals.empty?

      own = files.reject { |file| inside?(file, engine_dirs) }
      copies = own.select { |file| originals.key?(name_of(file)) }

      if copies.any?
        with_copies(own, copies, originals, applied_versions)
      elsif own.size != files.size && copied_elsewhere?(migrations_paths, engine_dirs, originals)
        own
      else
        files
      end
    end

    def with_copies(own, copies, originals, applied_versions)
      applied = nil
      dropped_copies = []
      kept_originals = originals.dup

      copies.group_by { |file| name_of(file) }.each do |name, named_copies|
        original = kept_originals[name]
        applied ||= Array(applied_versions.call)
        next kept_originals.delete(name) if named_copies.any? { |file| applied.include?(version_of(file)) }
        next kept_originals.delete(name) unless applied.include?(version_of(original))

        dropped_copies.concat(named_copies)
      end

      (own - dropped_copies) + kept_originals.values
    end

    def engine_files(engine_dirs)
      engine_dirs.flat_map { |dir| Dir["#{dir}/**/[0-9]*_*.rb"] }.index_by { |file| name_of(file) }
    end

    # Escalated on its own database: the copies live in that database's
    # migration path, so the primary database must not run the originals.
    def copied_elsewhere?(migrations_paths, engine_dirs, originals)
      listed = Array(migrations_paths).map { |path| File.expand_path(path.to_s) }
      other_dirs = configured_migration_paths - listed - engine_dirs
      other_dirs.any? do |dir|
        Dir["#{dir}/**/[0-9]*_*.rb"].any? { |file| originals.key?(name_of(file)) }
      end
    end

    def configured_migration_paths
      env = ActiveRecord::ConnectionHandling::DEFAULT_ENV.call.to_s
      ActiveRecord::Base.configurations.configs_for(env_name: env)
                        .flat_map { |config| Array(config.migrations_paths) }
                        .map { |path| File.expand_path(path.to_s) }
                        .uniq
    rescue StandardError
      []
    end

    def inside?(file, dirs)
      path = File.expand_path(file)
      dirs.any? { |dir| path.start_with?("#{dir}/") }
    end

    def name_of(file)
      parse(file)&.at(1)
    end

    def version_of(file)
      parse(file)&.first.to_i
    end

    def parse(file)
      File.basename(file).scan(ActiveRecord::Migration::MigrationFilenameRegexp).first
    end
  end

  # Prepended to ActiveRecord::MigrationContext by the engine.
  module MigrationContextFiles
    private

    def migration_files
      files = super
      # ActiveRecord::Migration.copy lists the source and destination with a
      # null schema migration; it must see every file to know what to copy.
      return files if schema_migration.is_a?(ActiveRecord::SchemaMigration::NullSchemaMigration)

      Escalated::MigrationPaths.select(files, migrations_paths, -> { applied_escalated_versions })
    end

    def applied_escalated_versions
      get_all_versions
    rescue ActiveRecord::ActiveRecordError
      []
    end
  end
end
