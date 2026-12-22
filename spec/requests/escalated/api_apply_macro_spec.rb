# frozen_string_literal: true

require 'rails_helper'

# contracts/staff-api-v1.md: a missing or non-integer macro_id is a 422.
RSpec.describe 'Staff API apply macro', type: :request do
  let(:admin) { create(:user, :admin) }
  let(:ticket) { create(:escalated_ticket) }
  let(:headers) do
    token = Escalated::ApiToken.create_token(admin, 'macro spec', ['*'])
    { 'Authorization' => "Bearer #{token[:plain_text_token]}" }
  end
  let(:path) { "/support/api/v1/tickets/#{ticket.reference}/macro" }

  it 'answers 422 when macro_id is missing' do
    post path, params: {}, headers: headers, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body['errors']).to have_key('macro_id')
  end

  it 'answers 422 when macro_id is not an integer' do
    ['abc', '12abc', 1.5].each do |value|
      post path, params: { macro_id: value }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_content), "macro_id #{value.inspect}"
    end
  end

  it 'answers 404 for an unknown macro id' do
    post path, params: { macro_id: 2_147_483_000 }, headers: headers, as: :json

    expect(response).to have_http_status(:not_found)
  end
end
