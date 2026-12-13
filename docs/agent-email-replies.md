# Agent reply by email

Staff can answer a ticket notification from their own mailbox. The reply
posts on the ticket as them, and the customer is emailed as for a reply
typed in the app. Off by default.

## Turning it on

```ruby
# config/initializers/escalated.rb
Escalated.configure do |config|
  config.inbound_email_enabled = true
  config.email_inbound_secret = ENV["ESCALATED_EMAIL_INBOUND_SECRET"] # a long random string
  config.email_domain = "support.example.com" # the domain your inbound provider receives
  config.agent_replies = { enabled: true }
end
```

or set `ESCALATED_AGENT_EMAIL_REPLIES=true` in the environment.

The inbound secret signs the reply addresses, so without it no agent address
is issued and the switches on the Settings page are hidden with a note. The
options can be set in config or on **Admin > Settings > Inbound email**; a
value saved there wins over config. Once the page has been saved, changing
the config or env value has no effect until the setting is changed back on
the page.

| Setting key | Config | Env | Default |
|---|---|---|---|
| `agent_replies_enabled` | `agent_replies[:enabled]` | `ESCALATED_AGENT_EMAIL_REPLIES` | `false` |
| `agent_replies_require_authentication` | `agent_replies[:require_authentication]` | `ESCALATED_AGENT_EMAIL_REPLIES_REQUIRE_AUTH` | `true` |
| `agent_replies_allowed_domains` | `agent_replies[:allowed_domains]` | | `[]` (any domain) |
| `agent_replies_notify_on_rejection` | `agent_replies[:notify_on_rejection]` | | `true` |
| `agent_replies_trusted_authserv_ids` | `agent_replies[:trusted_authserv_ids]` | `ESCALATED_AGENT_EMAIL_REPLIES_TRUSTED_AUTHSERV_IDS` (comma-separated) | `[]` (no header trusted) |
| `reopen_on_requester_reply` | `reopen_on_reply[:requester]` | `ESCALATED_REOPEN_ON_REQUESTER_REPLY` | `always` |
| `reopen_on_agent_reply` | `reopen_on_reply[:agent]` | `ESCALATED_REOPEN_ON_AGENT_REPLY` | `never` |
| `strip_quoted_requester_replies` | `strip_quoted_requester_replies` | `ESCALATED_STRIP_QUOTED_REQUESTER_REPLIES` | `false` |

A host that sets `config.agent_replies` or `config.reopen_on_reply` to a hash
gets these defaults for any key it leaves out. An unknown reopen value in
config falls back to the default; the Settings page refuses one.

## What changes in outgoing mail

While the option is on, every ticket notification sent to a staff member who
is not the ticket's requester carries a Reply-To bound to that person:

```
reply+{ticketId}.a{userId}.{mac}@{domain}
mac = first 16 hex characters of HMAC-SHA256("{ticketId}|{userId}|agent", email_inbound_secret)
```

Customers, staff who are the requester, and plain addresses (a department's
email, an escalation rule's `notification_recipients`) keep the ticket's
Reply-To (`reply+{ticketId}.{hmac8}@{domain}`), unchanged. With the option
off, every notification keeps exactly the Reply-To it had before.

The SLA breach and escalation notifications used to go out as one message to
the assignee, the department address and the rule's recipients together.
While the option is on they are sent as one message per recipient, so each
staff member gets their own Reply-To. With the option off they are sent as
before.

Notifications also start with a marker line, `##- Reply above this line -##`
(translated), and staff copies add: "Reply to this email to answer the
customer, or start with #note for an internal note." The assignment, SLA
breach and escalation copies also include the ticket description, so there is
something to answer. The marker is added only while agent replies or
requester stripping are on.

User ids are written into the address as they are, so they must match
`[A-Za-z0-9-]{1,64}`; a user whose id does not keeps the ticket's Reply-To.
With UUID ids the local part is about 70 characters, over the 64 that RFC
5321 allows. Many servers accept longer local parts, but this has not been
checked against each provider: send a test reply through your inbound
provider and your agents' mail clients before relying on it.

## What happens to an incoming reply

A message whose To, Delivered-To or X-Original-To (or the recipient the
adapter reports) has the agent address shape is handled here and never opens
a ticket. An auto-reply (`Auto-Submitted` other than `no`, `Precedence: bulk`,
`junk` or `auto_reply`, or `X-Autoreply` / `X-Autorespond`) is stored with
status `ignored` and no notice. Otherwise, in order:

| Check | Rejection reason | Notice |
|---|---|---|
| The address MAC verifies | `invalid_address` | no |
| The user it names exists | `unknown_user` | no |
| The ticket it names exists | `ticket_not_found` | yes |
| `From` equals the user's stored email (case-insensitive) | `sender_mismatch` | yes |
| The user is still an agent or admin and may reply to the ticket (department visibility and `config.ticket_access` apply; with roles on, `reply.create`) | `no_access` | yes |
| The `From` domain is in `allowed_domains`, when the list is set | `domain_not_allowed` | yes |
| Sender authentication passes, when `require_authentication` is on | `not_authenticated`, or `authentication_not_configured` for header results with no trusted authserv-id set | yes |
| Text is left after the quoted history is cut | `empty_body` | yes |

Identity comes from the signed address. `From` and sender authentication only
confirm it.

A rejected message is kept in `escalated_inbound_emails` with status
`rejected` and the reason in `error_message`, and is logged as a warning. The
notice goes to the address stored on the user's account, never to the `From`
address, at most three per person per hour (counted in `Rails.cache`), and
only while `notify_on_rejection` is on. It is marked
`Auto-Submitted: auto-generated` and has no Reply-To, so answering it cannot
post anything. It links to the ticket when `config.app_url` is set.

An accepted reply is posted with `Escalated::Services::TicketService.reply`,
so the usual events fire and the requester is emailed as usual. The ticket's
status then follows `reopen_on_reply[:agent]` (default `never`).

The inbound adapters do not store attachments, so an agent's emailed reply
posts its text only.

### Internal notes

If the first non-empty line of the reply is `#note` (on its own, any case),
that line is removed and the rest is saved as an internal note. With roles
and permissions on, this needs `reply.create_internal`. Notes notify no
customer and never reopen the ticket.

### An agent writing to the ticket's address

A staff member who replies to the ticket's own Reply-To (for example a copy
sent before the option was on) gets the behaviour from before: the message
opens a new ticket. Only the agent address posts.

## Sender authentication

The rule: DMARC passes for the `From` domain, or SPF and DKIM both pass for
domains aligned with it. "Aligned" is taken as the `From` domain itself or a
subdomain of it (DMARC's relaxed mode without the public suffix list).

Which results count:

- **SES receipt verdicts** always count. They come in the SNS notification,
  which AWS signs.
- **An `Authentication-Results` header** (Postmark, Mailgun, IMAP) counts only
  when its authserv-id, the name at the start of the header, is listed in
  `trusted_authserv_ids`. Only the first such header on the message is read.
  With the list empty no header counts: while `require_authentication` is on,
  those replies are rejected as `authentication_not_configured` and the agent
  is told an administrator has to finish the setup.

This fails closed on purpose. A provider that does not add an
`Authentication-Results` header of its own passes on the headers that came
with the message, so the first one can be one the sender wrote, saying
`dmarc=pass`.

Where each adapter gets the results:

| Adapter | Source |
|---|---|
| SES | The receipt verdicts in the SNS notification (`receipt.spfVerdict`, `dkimVerdict`, `dmarcVerdict`). The SPF domain is the envelope sender (`mail.source`); a DKIM domain is known only when the message has exactly one `DKIM-Signature`, so in practice SES replies pass on DMARC. |
| Postmark | The first `Authentication-Results` in the payload's `Headers` list. |
| Mailgun | The first `Authentication-Results` in `message-headers`. |
| IMAP | The topmost `Authentication-Results` header of the stored message. |

### Setting up sender checks

- **SES:** works as it is, using the verdicts in the receipt. If a
  notification arrives with no SPF, DKIM or DMARC verdict at all, the reply
  is rejected as `authentication_not_configured`.
- **IMAP:** open a message in the mailbox Escalated polls and look at its
  topmost `Authentication-Results` header. The first word, before the `;`,
  is your mail server's authserv-id (for example `mx.google.com` for Google
  Workspace, or your own host name). Enter it under Trusted mail servers on
  the Settings page, or in `ESCALATED_AGENT_EMAIL_REPLIES_TRUSTED_AUTHSERV_IDS`.
- **Postmark and Mailgun:** they may not add an `Authentication-Results`
  header that can be trusted. Postmark's documented inbound payload has
  `Received-SPF` and SpamAssassin headers but no `Authentication-Results`;
  Mailgun documents `X-Mailgun-Spf` and `X-Mailgun-Dkim-Check-Result` only
  when spam marking is on, and Escalated does not read those. Either put a
  receiving mail server of your own in front that writes
  `Authentication-Results` and list its authserv-id, or keep
  `require_authentication` on and take agent replies through SES or IMAP.
  Turning `require_authentication` off leaves the signed address and the
  `From` check as the only protection.

## Quoted history

An agent's emailed reply is always cut at the quoted message. A requester's
is cut when `strip_quoted_requester_replies` is on; new tickets are never cut,
so a forwarded message keeps its history.

The cut is made at the first of:

1. the marker line (any line between `##-` and `-##`, so every language works);
2. `-----Original Message-----`;
3. `On <date>, <name> wrote:`, also wrapped over two or three lines or quoted with `>`;
4. Outlook's `From:` line followed within four lines by `Sent:` or `Date:`, with the `____` rule above it.

Items 2 to 4 are also recognised in German, French, Spanish, Dutch and
Italian. HTML-only replies are cut at Gmail's `gmail_quote`, Apple Mail's
`blockquote type="cite"`, Outlook's `divRplyFwdMsg` / `appendonsend` or
border-top header block, or text matching the lines above; markup above the
cut is kept. If nothing is left above the cut, a requester's reply is kept
whole and an agent's is rejected (`empty_body`).

The pieces are `Escalated::Mail::MessageIdUtil` (the address),
`Escalated::Mail::SenderAuthentication`, `Escalated::Mail::QuotedReply`,
`Escalated::Support::InboundEmailSettings` and
`Escalated::Services::AgentEmailReplyService`, named after the escalated-laravel
reference.
