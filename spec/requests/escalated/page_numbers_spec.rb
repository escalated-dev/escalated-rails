# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'List page numbers', type: :request do
  let(:user) { create(:user, :admin) }

  before do
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user).and_return(user)
  end

  it 'opens a list for any page and page size' do
    ticket = create(:escalated_ticket, requester: user)

    ['page=0', 'page=-3', 'page=x', 'page[]=2', 'per_page=0', 'per_page=-1', 'per_page[]=5',
     "per_page=#{10**30}"].each do |query|
      get "/support/customer/tickets?#{query}", headers: { 'X-Inertia' => 'true' }
      expect(response).to have_http_status(:ok), query
      expect(response.body).to include(ticket.reference), query
    end

    # Far past the end, and not another page than the one asked for.
    [2_000_000, 10**30].each do |page|
      get "/support/customer/tickets?per_page=1&page=#{page}", headers: { 'X-Inertia' => 'true' }
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(ticket.reference)
    end
    get '/support/customer/tickets?per_page=1&page=2000000', headers: { 'X-Inertia' => 'true' }
    expect(response.parsed_body.dig('props', 'tickets', 'current_page')).to eq(2_000_000)
  end
end
