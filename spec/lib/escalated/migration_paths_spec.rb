# frozen_string_literal: true

require 'rails_helper'
require 'tmpdir'

# Real ActiveRecord against a scratch SQLite database. The engine's db/migrate
# is replaced by a small directory so each example can add the migration a
# "later release" ships, and the host's paths come from the engine initializer.
RSpec.describe Escalated::MigrationPaths do
  let(:root) { Dir.mktmpdir }
  let(:host_root) { File.join(root, 'host') }
  let(:host_dir) { File.join(host_root, 'db/migrate') }
  let(:engine_dir) { File.join(root, 'engine/db/migrate') }

  around do |example|
    ActiveRecord::Base.connection_handler.establish_connection(
      { adapter: 'sqlite3', database: File.join(root, 'host.sqlite3') }, role: :migration_paths_spec
    )
    ActiveRecord::Base.connected_to(role: :migration_paths_spec) { example.run }
  ensure
    ActiveRecord::Base.connection_handler.remove_connection_pool(
      'ActiveRecord::Base', role: :migration_paths_spec, shard: :default
    )
    FileUtils.remove_entry(root)
  end

  before do
    FileUtils.mkdir_p([host_dir, engine_dir])
    allow(described_class).to receive(:engine_paths).and_return([engine_dir])
    release_migration('001_create_escalated_widgets.rb', <<~RUBY)
      class CreateEscalatedWidgets < ActiveRecord::Migration[7.0]
        def change
          create_table(:escalated_widgets) { |t| t.string :name }
        end
      end
    RUBY
  end

  def release_migration(file, body)
    File.write(File.join(engine_dir, file), body)
  end

  def release_colour_migration
    release_migration('002_add_colour_to_escalated_widgets.rb', <<~RUBY)
      class AddColourToEscalatedWidgets < ActiveRecord::Migration[7.0]
        def change
          add_column :escalated_widgets, :colour, :string
        end
      end
    RUBY
  end

  def host_paths
    paths = Rails::Paths::Root.new(host_root)
    paths.add 'db/migrate'
    app = Struct.new(:root, :config).new(Pathname(host_root), Struct.new(:paths).new(paths))
    Escalated::Engine.instance.initializers.find { |entry| entry.name == 'escalated.migrations' }.run(app)
    paths['db/migrate'].expanded
  end

  def migrations_for(paths = host_paths)
    ActiveRecord::MigrationContext.new(paths)
  end

  # What `bin/rails escalated:install:migrations` does.
  def install_migrations(destination = host_dir)
    ActiveRecord::Migration.copy(destination, { 'escalated' => engine_dir })
  end

  def names(ctx)
    ctx.migrations.map(&:name)
  end

  def colour_column?
    ActiveRecord::Base.connection.column_exists?(:escalated_widgets, :colour)
  end

  it 'runs migrations a later release adds after the install generator copied the earlier ones' do
    install_migrations
    migrations_for.migrate
    release_colour_migration

    expect(migrations_for.needs_migration?).to be(true)
    migrations_for.migrate
    expect(colour_column?).to be(true)
  end

  it 'lists each migration once while copies and the engine originals both exist' do
    install_migrations
    release_colour_migration

    expect(names(migrations_for)).to eq(%w[AddColourToEscalatedWidgets CreateEscalatedWidgets])
    expect(migrations_for.migrations.find { |m| m.name == 'CreateEscalatedWidgets' }.filename).to start_with(host_dir)
  end

  it 'keeps hosts without copies migrating from the engine' do
    migrations_for.migrate
    release_colour_migration
    migrations_for.migrate

    expect(migrations_for.get_all_versions).to eq([1, 2])
    expect(colour_column?).to be(true)
  end

  it 'skips copies of migrations the host already ran from the engine' do
    migrations_for.migrate
    install_migrations

    expect { migrations_for.migrate }.not_to raise_error
    expect(migrations_for.needs_migration?).to be(false)
    expect(migrations_for.get_all_versions).to eq([1])

    release_colour_migration
    expect(migrations_for.pending_migration_versions).to eq([2])
  end

  it 'still copies migrations a later release adds' do
    install_migrations
    release_colour_migration

    copied = install_migrations
    expect(copied.map(&:name)).to eq(['AddColourToEscalatedWidgets'])
    expect(Dir.glob('*_add_colour_to_escalated_widgets.escalated.rb', base: host_dir).size).to eq(1)
  end

  context 'with Escalated on its own database' do
    let(:support_dir) { File.join(host_root, 'db/support_migrate') }

    before do
      configurations = ActiveRecord::DatabaseConfigurations.new(
        'test' => {
          'primary' => { 'adapter' => 'sqlite3', 'database' => File.join(root, 'primary.sqlite3') },
          'support' => { 'adapter' => 'sqlite3', 'database' => File.join(root, 'support.sqlite3'),
                         'migrations_paths' => support_dir }
        }
      )
      allow(ActiveRecord::Base).to receive(:configurations).and_return(configurations)
      install_migrations(support_dir)
    end

    it 'keeps its migrations off the primary database' do
      expect(names(migrations_for)).to be_empty
    end

    it 'runs migrations a later release adds on that database' do
      support = migrations_for([support_dir])
      support.migrate
      release_colour_migration

      expect(support.needs_migration?).to be(true)
      support.migrate
      expect(colour_column?).to be(true)
      expect(names(migrations_for)).to be_empty
    end
  end
end
