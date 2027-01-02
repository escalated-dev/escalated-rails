# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Ticket status and priority values', type: :request do
  let(:admin) { create(:user, :admin) }
  let(:ticket) { create(:escalated_ticket) }

  before do
    allow(Escalated.configuration).to receive_messages(notification_channels: [], webhook_url: nil)
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user).and_return(admin)
  end

  %w[admin agent].each do |panel|
    context "with the #{panel} panel" do
      let(:path) { "/support/#{panel}/tickets/#{ticket.id}" }

      it 'takes the number of a status or priority' do
        post "#{path}/status", params: { status: Escalated::Ticket.statuses[:closed] }, as: :json
        expect(response).to redirect_to(path)
        post "#{path}/priority", params: { priority: Escalated::Ticket.priorities[:urgent] }, as: :json
        expect(response).to redirect_to(path)

        ticket.reload
        expect(ticket).to have_attributes(status: 'closed', priority: 'urgent')
        expect(ticket.closed_at).to be_present
        expect(ticket.activities.find_by(action: 'status_changed').details['to']).to eq('closed')
      end

      it 'refuses a value that does not exist' do
        %w[status priority].each do |field|
          ['bogus', 99, ['open'], { a: 1 }, nil].each do |value|
            post "#{path}/#{field}", params: { field => value }, as: :json
            expect(response).to have_http_status(:unprocessable_content)
            expect(response.parsed_body['errors']).to have_key(field)
          end
          post "#{path}/#{field}", params: { field => 'bogus' }
          expect(response).to redirect_to(path)
        end
        expect(ticket.reload).to have_attributes(status: 'open', priority: 'medium')
      end
    end
  end

  it 'refuses a priority that does not exist in the staff API' do
    token = Escalated::ApiToken.create_token(admin, 'values spec', ['*'])[:plain_text_token]
    { 'bogus' => :unprocessable_content, 3 => :ok, 'low' => :ok }.each do |value, status|
      patch "/support/api/v1/tickets/#{ticket.reference}/priority",
            params: { priority: value }, headers: { 'Authorization' => "Bearer #{token}" }, as: :json
      expect(response).to have_http_status(status), value.to_s
    end
    expect(ticket.reload.priority).to eq('low')
  end
end
