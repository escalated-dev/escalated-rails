# frozen_string_literal: true

# Exercise the dummy Rails host on loopback with disposable users and tokens.
ENV['RAILS_ENV'] = 'test'
ENV['ESCALATED_TEST_ADAPTER'] = 'sqlite3'
require_relative 'dummy/config/environment'
require 'rackup/handler/webrick'
require 'tmpdir'
require 'faker'
require 'factory_bot_rails'

module Conformance
  extend FactoryBot::Syntax::Methods

  module_function

  def setup_database(path)
    ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: path)
    ActiveRecord::Migration.verbose = false
    [File.expand_path('dummy/db/migrate', __dir__), ActiveStorage::Engine.root.join('db/migrate'),
     File.expand_path('../db/migrate', __dir__)].each do |directory|
      ActiveRecord::MigrationContext.new(directory).migrate
    end
    FactoryBot.definition_file_paths = [File.join(__dir__, 'factories')]
    FactoryBot.find_definitions
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    Escalated.configure do |config|
      config.mcp = { enabled: true }
      config.inbound_email_enabled = true
      config.postmark_inbound_token = SecureRandom.hex(32)
    end
  end

  def credentials(agent, admin)
    verifier = SecureRandom.urlsafe_base64(48)
    extension = 'a' * 32
    consent = { redirect_uri: "https://#{extension}.chromiumapp.org/", client_name: 'Conformance',
                code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false) }
    {
      'TOKEN' => Escalated::ApiToken.create_token(agent, 'Agent', ['agent'])[:plain_text_token],
      'MAIL_TOKEN' => Escalated::ApiToken.create_token(agent, 'Mail', ['agent'])[:plain_text_token],
      'MCP_TOKEN' => Escalated::ApiToken.create_token(agent, 'MCP', ['agent'], nil, kind: 'mcp')[:plain_text_token],
      'ADMIN_TOKEN' => Escalated::ApiToken.create_token(admin, 'Admin', %w[agent admin])[:plain_text_token],
      'REVOCABLE_TOKEN' => Escalated::ApiToken.create_token(agent, 'Revocable', ['agent'])[:plain_text_token],
      'CONNECT_VERIFIER' => verifier, 'CONNECT_REDIRECT_URI' => consent[:redirect_uri],
      'CONNECT_CODE' => Escalated::ExtensionCode.issue(agent, consent, extension),
      'CONNECT_CODE_2' => Escalated::ExtensionCode.issue(agent, consent, extension),
      'POSTMARK_TOKEN' => Escalated.configuration.postmark_inbound_token,
      'POSTMARK_PATH' => '/support/inbound/postmark', 'FORBIDDEN_TRANSITION' => 'open:live',
      'PAGES' => File.expand_path('fixtures/escalated-pages.json', __dir__)
    }
  end

  def seed
    agent = create(:user, :agent)
    other = create(:user, :agent)
    admin = create(:user, :admin)
    customer = create(:user, email: 'customer@conformance.test')
    department = create(:escalated_department)
    [agent, other, admin].each do |user|
      create(:escalated_agent_profile, user: user)
      department.agents << user
    end
    [nil, nil, other.id].each do |id|
      create(:escalated_ticket, :open, requester: customer, department: department, assigned_to: id)
    end
    create(:escalated_canned_response, creator: admin)
    Escalated::Macro.create!(name: 'Raise priority', actions: [{ type: 'priority', value: 'high' }],
                             is_shared: true, creator: admin)
    # The dummy host has no login system. Bind a random test session to the
    # admin only for page requests. REST and MCP still require bearer tokens.
    cookie = SecureRandom.hex(32)
    Escalated::ApplicationController.define_method(:current_user) do
      admin if request.cookies['staff_test'] == cookie
    end
    credentials(agent, admin).merge('WEB_SESSION' => "staff_test=#{cookie}")
  end

  def exercise(suite)
    fixture = seed
    server = Rackup::Handler::WEBrick::Server.new(Rails.application, BindAddress: '127.0.0.1', Port: 0,
                                                                     AccessLog: [], Logger: WEBrick::Log.new($stderr))
    fixture['URL'] = "http://127.0.0.1:#{server.config[:Port]}/support/api/v1"
    fixture.each do |key, value|
      $stdout.puts "::add-mask::#{value}" if ENV['GITHUB_ACTIONS'] && key.match?(/TOKEN|CONNECT|WEB_SESSION/)
    end
    env = fixture.transform_keys { |key| "ESCALATED_CONFORMANCE_#{key}" }
    worker = Thread.new { server.start }
    begin
      results = %w[test test:mail test:mcp test:ui].map do |name|
        token = name == 'test:mail' ? fixture.fetch('MAIL_TOKEN') : fixture.fetch('TOKEN')
        system(env.merge('ESCALATED_CONFORMANCE_TOKEN' => token), 'npm', 'run', name, chdir: suite)
      end
      results.all?
    ensure
      server.shutdown
      worker.join
    end
  end
end

success = Dir.mktmpdir do |dir|
  Conformance.setup_database(File.join(dir, 'fixture.sqlite3'))
  Conformance.exercise(File.expand_path(ARGV.fetch(0)))
ensure
  ActiveRecord::Base.connection_pool.disconnect!
end
exit(success)
