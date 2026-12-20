# frozen_string_literal: true

require 'rails_helper'
require 'tmpdir'

RSpec.describe Escalated::Engine do
  def migration_paths(root)
    paths = Rails::Paths::Root.new(root)
    paths.add 'db/migrate'
    app = Struct.new(:root, :config).new(Pathname(root), Struct.new(:paths).new(paths))
    initializer = described_class.instance.initializers.find { |entry| entry.name == 'escalated.migrations' }
    initializer.run(app)
    paths['db/migrate'].expanded
  end

  it 'loads each installed migration once after the generator copies it' do
    Dir.mktmpdir do |root|
      host = File.join(root, 'db/migrate')
      FileUtils.mkdir_p(host)
      source = described_class.root.join('db/migrate/001_create_escalated_departments.rb')
      FileUtils.cp(source, File.join(host, '20261220000001_create_escalated_departments.escalated.rb'))

      migrations = ActiveRecord::MigrationContext.new(migration_paths(root)).migrations
      expect(migrations.map(&:name).count('CreateEscalatedDepartments')).to eq(1)
    end
  end

  it 'keeps engine migrations available to hosts without installed copies' do
    Dir.mktmpdir do |root|
      migrations = ActiveRecord::MigrationContext.new(migration_paths(root)).migrations
      expect(migrations.map(&:name)).to include('CreateEscalatedDepartments')
    end
  end
end
