# Inbound email

## Inbound Email

Create and reply to tickets from incoming emails. Supports **Mailgun**, **Postmark**, **AWS SES** webhooks, and **IMAP** polling.

### Enable

```ruby
# config/initializers/escalated.rb
Escalated.configure do |config|
  config.inbound_email_enabled = true
  config.inbound_email_adapter = :mailgun
  config.inbound_email_address = "support@yourapp.com"

  # Signs the Reply-To on outbound mail (reply+{id}.{hmac8}@domain). Once set,
  # only that signed address links an inbound email to a ticket.
  config.email_domain = "support.yourapp.com"
  config.email_inbound_secret = ENV["ESCALATED_EMAIL_INBOUND_SECRET"]

  # Mailgun
  config.mailgun_signing_key = ENV["ESCALATED_MAILGUN_SIGNING_KEY"]

  # Postmark
  config.postmark_inbound_token = ENV["ESCALATED_POSTMARK_INBOUND_TOKEN"]

  # AWS SES
  config.ses_region = "us-east-1"
  config.ses_topic_arn = ENV["ESCALATED_SES_TOPIC_ARN"]

  # IMAP
  config.imap_host = ENV["ESCALATED_IMAP_HOST"]
  config.imap_port = 993
  config.imap_encryption = :ssl
  config.imap_username = ENV["ESCALATED_IMAP_USERNAME"]
  config.imap_password = ENV["ESCALATED_IMAP_PASSWORD"]
  config.imap_mailbox = "INBOX"
end
```

### Webhook URLs

| Provider | URL |
|----------|-----|
| Mailgun | `POST /support/inbound/mailgun` |
| Postmark | `POST /support/inbound/postmark` |
| AWS SES | `POST /support/inbound/ses` |

### IMAP Polling

Schedule `Escalated::PollImapJob` with Solid Queue, Sidekiq, or whenever:

```ruby
# config/recurring.yml (Solid Queue)
poll_imap:
  class: Escalated::PollImapJob
  schedule: every minute
```

A run handles up to 50 messages, oldest first, and marks each one read after its outcome is saved. If a run stops halfway, the next one continues with what is still unread. A message that cannot be read is recorded as failed and marked read. After a database error the message stays unread and is tried again.

A message the server refuses to hand over stays unread and does not count towards the 50; after 50 refusals the run stops. If the server refuses to mark a message read, the run goes on with the next one. Later runs only try to mark it read again; such messages do not count towards the 50 either, up to 500 a run. After a run that stopped early, the next one goes on with the messages after it, up to the newest one there was when that pass began, and then turns to the oldest again, so mail that stays unread does not block newer mail.

Only one run at a time polls a mailbox. That lock is kept in `Rails.cache`, so with several workers use a cache store shared between them, such as Solid Cache, Redis or Memcached. The file and memory stores are only for one worker. A run whose lock disappears, for example because the cache was cleared, stops before its next message.

### Features

- Thread detection via the signed Reply-To address when `email_inbound_secret` is set; without a secret, via our `In-Reply-To` / `References` Message-IDs and the subject reference
- Replies accepted only from the ticket's requester (the guest email or the requester's email, case-insensitive) and posted as that requester. Staff identity is never taken from the `From` header. Any other sender gets a new ticket of their own
- Agent reply by email, off by default: staff answer from their mailbox through a Reply-To signed for them (see [agent-email-replies.md](agent-email-replies.md))
- Guest tickets for unknown senders with auto-derived display names
- Resolved or closed tickets reopen when the requester replies by email (`reopen_on_reply`, below)
- Duplicate detection via `Message-ID` headers
- Attachments are saved on the new ticket or the reply from every adapter: Postmark's `Attachments` (inline images included), the `attachment-1` ... `attachment-N` files of a Mailgun forwarding route, and the MIME parts of SES mail (inline or stored in S3) and of mail polled over IMAP. They are kept within `max_attachments`, `max_attachment_size_kb` and the content types uploads allow, and a file name loses any path. Executable and script types are skipped, and a skipped file is logged while the message is still kept. Mailgun stored-message notifications list attachments as URLs, which are not fetched
- Audit logging of every inbound email
- All settings configurable from admin panel with env fallback

### Reopening and quoted history

What an emailed reply does to a resolved or closed ticket is set separately
for requester and agent replies, in config or on the Settings page (a saved
value wins):

```ruby
config.reopen_on_reply = { requester: "always", agent: "never" } # the defaults
config.strip_quoted_requester_replies = false # the default
```

| Value | Resolved ticket | Closed ticket |
|---|---|---|
| `always` | reopens | reopens |
| `resolved_only` | reopens | stays closed |
| `never` | stays resolved | stays closed |

`ESCALATED_REOPEN_ON_REQUESTER_REPLY`, `ESCALATED_REOPEN_ON_AGENT_REPLY` and
`ESCALATED_STRIP_QUOTED_REQUESTER_REPLIES` set the config defaults. With
`strip_quoted_requester_replies` on, a requester's emailed reply is saved
without the quoted history below it; the rules are in
[agent-email-replies.md](agent-email-replies.md#quoted-history).

## SES mail stored in S3

For an SES receipt rule that stores raw MIME in S3, send its notifications to the
configured SNS topic. Restrict who can publish to that topic. Grant the reader
`s3:GetObject` only on the mail prefix. Use a dedicated bucket with no unrelated
files. The reader expects raw MIME and cannot decrypt SES client-side encryption.

Set `ESCALATED_SES_S3_BUCKET` to that exact bucket and `ESCALATED_SES_S3_REGION`
to its region. Use `ESCALATED_SES_S3_KEY`, `ESCALATED_SES_S3_SECRET` and optionally
`ESCALATED_SES_S3_SESSION_TOKEN`, or the standard `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`. Keep credentials outside source control.

Inline content takes precedence. With no bucket or a different bucket, the
adapter makes no S3 request and retains its previous behavior. For the configured
bucket, a failed, incomplete, empty or oversized read (over 40 MiB) returns HTTP
500 so SNS can retry before a ticket is created. Attachments in the stored message are saved like those of inline mail.
