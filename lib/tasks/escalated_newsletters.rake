# frozen_string_literal: true

namespace :escalated do
  namespace :newsletters do
    unless Rake::Task.task_defined?('escalated:newsletters:dispatch')
      desc 'Plan scheduled newsletters whose time has come and dispatch a batch of pending deliveries.'
      task dispatch: :environment do
        unless Escalated.configuration.enable_newsletters?
          puts 'Newsletter feature disabled - skipping.'
          next
        end

        # One that cannot be planned does not hold up the others.
        failed = []
        Escalated::Newsletter.due.find_each do |newsletter|
          puts "Planning newsletter ##{newsletter.id}"
          Escalated::Newsletter::Planner.new.plan(newsletter, due: true)
        rescue StandardError => e
          Rails.logger.error("[Escalated] Could not plan newsletter ##{newsletter.id}: #{e.class}: #{e.message}")
          failed << newsletter.id
        end

        puts 'Dispatching batch...'
        Escalated::Newsletter::Dispatcher.new.dispatch_batch
        raise "Could not plan newsletters: #{failed.join(', ')}. See the log." if failed.any?

        puts 'Done.'
      end
    end
  end
end
