# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Escalated newsletter HTTP layer', type: :request do
  let(:admin) { create(:user, :admin, email: 'admin@example.com') }
  let(:agent) { create(:user, :agent, email: 'agent@example.com') }

  before do
    allow(Escalated.configuration).to receive(:enable_newsletters?).and_return(true)
    allow(Escalated.configuration).to receive_messages(
      newsletter_default_from: 'news@example.com',
      newsletter_default_reply_to: 'reply@example.com',
      newsletter_default_theme: 'default',
      newsletter_rate_limit_per_minute: 60,
      newsletter_batch_size: 50,
      newsletter_tracking_enabled?: true,
      app_url: 'https://app.test',
      notification_channels: [],
      webhook_url: nil
    )
  end

  def sign_in_as(user)
    # rubocop:disable-next RSpec/AnyInstance
    allow_any_instance_of(Escalated::ApplicationController).to receive(:current_user).and_return(user)
  end

  describe 'admin campaign routes' do
    it 'renders the newsletter index Inertia page for admins' do
      sign_in_as(admin)
      create(:escalated_newsletter, status: 'draft')

      get '/support/admin/newsletters'

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('Escalated/Admin/Newsletters/Index')
    end

    it 'creates a draft newsletter' do
      sign_in_as(admin)
      list = create(:escalated_newsletter_list)

      expect do
        post '/support/admin/newsletters',
             params: {
               subject: 'June update',
               from_email: 'news@example.com',
               target_list_id: list.id,
               status: 'draft',
               body_markdown: 'Hello'
             }
      end.to change(Escalated::Newsletter, :count).by(1)

      expect(response).to have_http_status(:redirect)
    end

    it 'blocks non-admins before newsletter management' do
      sign_in_as(agent)

      get '/support/admin/newsletters'

      expect(response).to have_http_status(:redirect)
    end

    it 'enforces newsletter manage permission while roles & permissions is on' do
      role = create(:escalated_role)
      role.users << admin
      Escalated.configuration.access = { roles_permissions: true }
      sign_in_as(admin)

      get '/support/admin/newsletters'

      expect(response).to have_http_status(:forbidden)
    ensure
      Escalated.configuration.access = {}
    end

    it 'requires newsletters.send for test sends while roles & permissions is on' do
      manage = create(:escalated_permission, slug: 'newsletters.manage')
      role = create(:escalated_role)
      role.permissions << manage
      role.users << admin
      Escalated.configuration.access = { roles_permissions: true }
      sign_in_as(admin)
      list = create(:escalated_newsletter_list)

      post '/support/admin/newsletters/test',
           params: {
             subject: 'Test',
             from_email: 'news@example.com',
             target_list_id: list.id,
             status: 'draft',
             body_markdown: 'Hello'
           }

      expect(response).to have_http_status(:forbidden)
    ensure
      Escalated.configuration.access = {}
    end
  end

  it 'keeps a draft that started sending while it was being deleted' do
    sign_in_as(admin)
    newsletter = create(:escalated_newsletter, status: 'draft')
    stale = Escalated::Newsletter.find(newsletter.id)
    newsletter.update!(status: 'sending')
    allow(Escalated::Newsletter).to receive(:find).and_return(stale)

    delete "/support/admin/newsletters/#{newsletter.id}"

    expect(response).to have_http_status(:unprocessable_content)
    expect(Escalated::Newsletter.where(id: newsletter.id)).to exist
  end

  describe 'editing a newsletter' do
    let(:newsletter) { create(:escalated_newsletter, status: 'draft', subject: 'Before') }

    def edit(status: 'draft')
      put "/support/admin/newsletters/#{newsletter.id}",
          params: { subject: 'After', from_email: 'news@example.com', target_list_id: newsletter.target_list_id,
                    status: status, body_markdown: 'Hello' }
    end

    %w[sending sent paused failed].each do |status|
      it "refuses while it is #{status}" do
        newsletter.update!(status: status)
        sign_in_as(admin)

        edit

        expect(response).to have_http_status(:unprocessable_content)
        expect(newsletter.reload).to have_attributes(subject: 'Before', status: status)
      end
    end

    it 'needs the send permission to change a scheduled one' do
      role = create(:escalated_role)
      role.permissions << create(:escalated_permission, slug: 'newsletters.manage')
      role.users << admin
      Escalated.configuration.access = { roles_permissions: true }
      sign_in_as(admin)

      edit
      expect(newsletter.reload.subject).to eq('After')

      newsletter.update!(status: 'scheduled', subject: 'Before', scheduled_at: 1.day.from_now)
      edit
      expect(response).to have_http_status(:forbidden)
      expect(newsletter.reload).to have_attributes(subject: 'Before', status: 'scheduled')

      role.permissions << create(:escalated_permission, slug: 'newsletters.send')
      edit
      expect(newsletter.reload).to have_attributes(subject: 'After', status: 'draft')
    ensure
      Escalated.configuration.access = {}
    end
  end

  describe 'admin list/template/settings routes' do
    before { sign_in_as(admin) }

    it 'creates and shows a static newsletter list' do
      post '/support/admin/newsletters/lists',
           params: { name: 'Customers', kind: 'static', description: 'Customers' }

      expect(response).to have_http_status(:redirect)
      list = Escalated::NewsletterList.last

      get "/support/admin/newsletters/lists/#{list.id}"
      expect(response.body).to include('Escalated/Admin/Newsletters/Lists/Show')
    end

    it 'creates a template and renders newsletter settings' do
      post '/support/admin/newsletters/templates',
           params: { name: 'Default', theme: 'default', body_markdown: 'Hello' }

      expect(response).to have_http_status(:redirect)
      expect(Escalated::NewsletterTemplate.count).to eq(1)

      get '/support/admin/newsletters/settings'
      expect(response.body).to include('Escalated/Admin/Newsletters/Settings')
    end
  end

  describe 'public tracking routes' do
    let(:contact) { create(:escalated_contact, email: 'reader@example.com') }
    let(:newsletter) { create(:escalated_newsletter, status: 'sending') }
    let(:delivery) do
      create(:escalated_newsletter_delivery, newsletter: newsletter, contact: contact, status: 'sent',
                                             tracking_token: 'abc123')
    end

    it 'returns a tracking pixel and records opens' do
      get "/escalated/n/o/#{delivery.tracking_token}.gif"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('image/png')
      expect(delivery.reload.opened_at).to be_present
    end

    def link_newsletter(url)
      allow(Escalated.configuration).to receive(:newsletter_markdown_renderer).and_return(->(markdown) { markdown })
      newsletter.update!(body_markdown: %(<a href="#{url}">Read</a>))
    end

    it 'follows a signed link from the mail, also after the newsletter is gone' do
      link_newsletter('https://example.com/path')
      href = Escalated::Newsletter::Renderer.new.render(delivery)[%r{href="https://app\.test(/escalated/n/c/[^"]+)"}, 1]
      newsletter.destroy!

      get href
      expect(response).to redirect_to('https://example.com/path')

      get href.sub(/u=[^&]+/, "u=#{Base64.urlsafe_encode64('https://other.example', padding: false)}")
      expect(response).to have_http_status(:bad_request)
    end

    it 'follows an unsigned link only to a link in that newsletter' do
      link_newsletter('https://example.com/path')

      [[delivery.tracking_token, 'https://example.com/path', :found],
       [delivery.tracking_token, 'https://other.example/', :bad_request],
       ['missing', 'https://example.com/path', :bad_request]].each do |token, target, status|
        get "/escalated/n/c/#{token}", params: { u: Base64.urlsafe_encode64(target, padding: false) }
        expect(response).to have_http_status(status), target
      end
      expect(delivery.reload.clicks_count).to eq(1)
    end

    it 'rejects invalid destinations' do
      get "/escalated/n/c/#{delivery.tracking_token}", params: { u: Base64.urlsafe_encode64('javascript:alert(1)') }
      expect(response).to have_http_status(:bad_request)
    end

    it 'unsubscribes without authentication or CSRF' do
      post "/escalated/n/u/#{delivery.tracking_token}"

      expect(response).to have_http_status(:ok)
      expect(contact.reload.marketing_opt_out_at).to be_present
    end

    it 'returns 200 for missing view-in-browser tokens' do
      get '/escalated/n/v/missing-token'

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('This email is no longer available.')
    end

    it 'returns 404 while newsletters are disabled' do
      allow(Escalated.configuration).to receive(:enable_newsletters?).and_return(false)

      get "/escalated/n/o/#{delivery.tracking_token}.gif"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'ESP webhooks' do
    it 'maps provider payloads to tracker events' do
      delivery = create(:escalated_newsletter_delivery, status: 'sent', tracking_token: 'tok123')

      post '/escalated/webhooks/newsletter/postmark',
           params: {
             RecordType: 'Bounce',
             MessageID: "n-#{delivery.newsletter_id}-#{delivery.tracking_token}@app.test",
             Type: 'HardBounce',
             Description: 'Mailbox unavailable'
           }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('ok' => true)
      expect(delivery.reload.status).to eq('bounced')
    end

    def post_event(provider, body, type = 'application/json')
      post "/escalated/webhooks/newsletter/#{provider}", params: body, headers: { 'CONTENT_TYPE' => type }
      response.status
    end

    it 'reads the events as each provider posts them' do
      by_provider = %w[sendgrid mailgun ses].index_with { create(:escalated_newsletter_delivery, status: 'sent') }
      id = by_provider.transform_values { |delivery| "n-#{delivery.newsletter_id}-#{delivery.tracking_token}@app.test" }
      mail = { messageId: '0100019a-provider-id-000000',
               headers: [{ name: 'Subject', value: 'Hi' }, { name: 'Message-ID', value: "<#{id['ses']}>" }] }
      ses = { eventType: 'Bounce', mail: mail, bounce: { bounceType: 'Permanent' } }.to_json

      post_event('sendgrid', [{ event: 'dropped', 'smtp-id': id['sendgrid'], reason: 'Bounced Address' }].to_json)
      post_event('mailgun', { 'event-data': { event: 'failed', severity: 'permanent',
                                              message: { headers: { 'message-id': id['mailgun'] } } } }.to_json)
      post_event('ses', { Type: 'Notification', Message: ses }.to_json, 'text/plain; charset=UTF-8')

      expect(by_provider.transform_values { |delivery| delivery.reload.status }.values).to all(eq('bounced'))
    end

    it 'reads the feedback notifications of an SES identity' do
      { 'Bounce' => 'bounced', 'Complaint' => 'complained' }.each do |type, status|
        delivery = create(:escalated_newsletter_delivery, status: 'sent')
        id = "<n-#{delivery.newsletter_id}-#{delivery.tracking_token}@app.test>"
        message = { notificationType: type, bounce: { bounceType: 'Permanent' },
                    mail: { messageId: '0100019a', headers: [{ name: 'Message-ID', value: id }] } }

        post_event('ses', { Type: 'Notification', Message: message.to_json }.to_json, 'text/plain; charset=UTF-8')

        expect(delivery.reload.status).to eq(status)
      end
    end

    it 'suppresses an address after a SendGrid bounce, not after a temporary block' do
      bounced, blocked = create_list(:escalated_newsletter_delivery, 2, status: 'sent')
      events = { 'bounce' => bounced, 'blocked' => blocked }.map do |type, delivery|
        { event: 'bounce', type: type, 'smtp-id': "<n-#{delivery.newsletter_id}-#{delivery.tracking_token}@app.test>" }
      end
      post_event('sendgrid', events.to_json)

      expect([bounced, blocked].map { |delivery| delivery.reload.status }).to eq(%w[bounced sent])
    end

    it 'suppresses an address after a SendGrid drop only when the address is the reason' do
      reasons = { 'Bounced Address' => 'bounced', 'Invalid' => 'bounced', 'Unsubscribed Address' => 'bounced',
                  'Spam Reporting Address' => 'bounced', 'Invalid SMTPAPI header' => 'sent', 'Spam Content' => 'sent',
                  'Recipient List over Package Quota' => 'sent' }
      deliveries = reasons.transform_values { create(:escalated_newsletter_delivery, status: 'sent') }
      events = deliveries.map do |reason, delivery|
        { event: 'dropped', reason: reason,
          'smtp-id': "<n-#{delivery.newsletter_id}-#{delivery.tracking_token}@app.test>" }
      end
      post_event('sendgrid', events.to_json)

      expect(deliveries.transform_values { |delivery| delivery.reload.status }).to eq(reasons)
    end

    it 'ignores a body of another shape' do
      bodies = ['[]', '1', 'null', '[1]', '{"event-data": [1]}', '{"Message": "[1]", "mail": "x"}',
                '{"Message": {"eventType": "Open", "mail": {"headers": {"name": "x"}, "commonHeaders": [1]}}}',
                '{"Message": "not json", "eventType": "Bounce", "bounce": "x"}',
                '{"event-data": {"event": "failed", "message": "x", "delivery-status": [1]}}']

      %w[postmark sendgrid mailgun ses].product(bodies).each do |provider, body|
        expect(post_event(provider, body)).to eq(200), "#{provider}: #{body}"
      end
    end
  end
end
