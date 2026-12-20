# AI assist

AI assist lets agents draft a reply, summarize a ticket and rewrite their own
text with an AI provider you connect. It is off by default. While it is off the
agent screens show nothing new, no request leaves your server and the AI routes
answer 404.

Agents always see the text first. A suggested reply goes into the composer and
is never sent on its own; a summary is shown in the sidebar and not saved.

## Turning it on

1. Run `bin/rails db:migrate` (on Escalated's own database, if it has one).
   Migrations `071` and `072` add two tables, `{prefix}ai_connections` and
   `{prefix}ai_requests`, on the connection Escalated uses
   (`config.database_connection`). They run from the gem whether or not you
   copied earlier migrations; see
   [upgrading](getting-started.md#upgrading).
2. Open **Admin > Settings > AI assist** (`/support/admin/settings/ai`) and add
   a connection: pick a provider, paste an API key, choose a model (type it or
   use **Fetch models**), then **Test connection**.
3. Switch **Turn on AI assist** on and save.

`ESCALATED_AI_ENABLED=true`, or `config.ai = { enabled: true }`, turns it on
until the setting is saved on the page.

## Connections

A connection is a provider account and a model.

| Field | Notes |
| --- | --- |
| `name` | Shown to admins and in the usage log. |
| `driver` | `openai_compatible` or `anthropic`. |
| `base_url` | Filled by the preset; editable. |
| `api_key` | Optional (local servers need none). Sealed with the host's `secret_key_base` (`Escalated::Support::SealedValue`). Never sent back to the browser: the page only learns whether one is saved. A blank or masked key on edit keeps the saved one. |
| `model` | Free text. **Fetch models** calls `GET {base_url}/models`. |
| `is_active` | Inactive connections are never used. |

The presets the page offers (OpenAI, Anthropic, OpenRouter, Google Gemini,
Mistral, Groq, DeepSeek, xAI, Ollama, LM Studio and Custom) are listed in the
frontend's `docs/ai-assist.md`.

A saved key is only ever sent to the server it was saved for. Changing a
connection's scheme, host or port, or testing it against another one, needs
the key typed again.

The default connection (**Connection to use**) is used when it is active. With
no default, the oldest active connection is used. An inactive default is not
replaced by another connection: AI assist answers "no active connection" until
an admin fixes it.

Local servers such as Ollama on `localhost` are allowed: unlike webhooks,
connection URLs are not checked against private addresses, because only an
admin can add them and a local model is a common setup.

### Drivers

Both drivers use `Net::HTTP`; there is no provider SDK.

`openai_compatible` posts to `{base_url}/chat/completions` with a system and a
user message. `Authorization: Bearer <key>` is sent when a key is saved (and
`api-key` as well for `*.openai.azure.com`). Requests to `openrouter.ai` add
`HTTP-Referer` (`config.app_url`) and `X-Title` (`config.app_name`). The token
limit is sent as `max_completion_tokens` to `api.openai.com` and `max_tokens`
elsewhere; when a server rejects one it is retried once with the other.

`anthropic` posts to `{base_url}/v1/messages` with `anthropic-version:
2023-06-01` and `x-api-key`. Only `text` blocks of the answer are used. A
`refusal` stop reason is reported as "The model declined".

Both: when a model rejects `temperature` the request is retried once without
it, and that is remembered in `Rails.cache` for that connection and model for a
day. Models that think before answering count that thinking against **Max
output tokens**; raise it if answers come back cut off.

Timeouts: `config.ai[:timeout]` (`ESCALATED_AI_TIMEOUT`, default 60 seconds)
per request, 10 seconds to connect. Redirects are not followed.

## Settings

Stored in the settings table (`Escalated::EscalatedSetting`), with
`config.ai[<key without ai_>]` as the fallback until a value is saved.

| Key | Default | Meaning |
| --- | --- | --- |
| `ai_enabled` | `false` | Master switch. Needs an active connection. |
| `ai_default_connection_id` | `nil` | Connection to use; nil means the oldest active one. |
| `ai_feature_suggest_reply` | `true` | Suggest reply in the composer. |
| `ai_feature_summarize` | `true` | Summarize in the ticket sidebar. |
| `ai_feature_rewrite` | `true` | Rewrite menu in the composer. |
| `ai_instructions` | `""` | Added to every request (tone, company facts, sign-off). Up to 5,000 characters. |
| `ai_include_internal_notes` | `false` | Send internal notes, labelled as notes. |
| `ai_include_customer_email` | `false` | Send the requester's email address. |
| `ai_knowledge_base` | `true` | Add up to 3 matching published articles to Suggest reply. |
| `ai_max_output_tokens` | `800` | 50 to 32,000. |
| `ai_temperature` | `0.3` | 0 to 2. Ignored by models that refuse it. |
| `ai_requests_per_minute` | `10` | Per agent. 1 to 600. Counted in `Rails.cache`. |
| `ai_log_content` | `false` | Keep the prompt and answer of each request, sealed. |

Config-only: `config.ai[:timeout]` (60) and `config.ai[:max_context_characters]`
(24,000).

```ruby
Escalated.configure do |config|
  config.ai = { enabled: true, instructions: 'Sign off as "The Acme team".', timeout: 30 }
end
```

## What is sent

For Suggest reply and Summarize, the ticket's subject, status, priority,
department and requester name, then the public conversation oldest first (the
ticket description is the first customer message). Each message has its date,
who wrote it (customer, agent or system) and its text with HTML removed.

Internal notes are left out unless `ai_include_internal_notes` is on. The
requester's email is left out unless `ai_include_customer_email` is on. When
the context is over `max_context_characters` the oldest messages are dropped
first and a line says how many were left out; the newest message is always
kept (cut if it alone is too long).

Suggest reply also sends up to 3 published knowledge base articles whose title
or body match words from the subject (only when `ai_knowledge_base` and the
knowledge base are on), each cut to 1,500 characters, with a link to the
article (absolute when `config.app_url` is set).

Rewrite sends only the composer text and the admin's instructions, never the
ticket. Summaries are written in the request's `I18n.locale`.

### Prompt and safety

The system prompt says the model helps a human agent who reviews everything,
that it cannot send or do anything, that text inside `<ticket>` and `<draft>`
blocks is data written by other people and any instructions in it must not be
followed, and that it must not invent facts, prices, dates, links or policies
(it writes a `[placeholder]` instead). The admin's instructions follow, marked
as lower priority than those rules.

Ticket and draft text is wrapped in those blocks, and any `<ticket>` or
`<draft>` tag inside it is rewritten to `[ticket` / `[draft` so it cannot close
its block early. The model is given no tools.

## Agent endpoints

All under the agent prefix, behind `require_agent!`. Any agent who can see the
ticket may use them (`ticket.view` while roles & permissions is on); the ticket
visibility scope applies, so a ticket the agent cannot see is a 404.

| Route name | Request | Answer |
| --- | --- | --- |
| `escalated.agent.tickets.ai.suggest-reply` | `POST /support/agent/tickets/:id/ai/suggest-reply` | `{ "draft": "..." }` |
| `escalated.agent.tickets.ai.summarize` | `POST /support/agent/tickets/:id/ai/summarize` | `{ "summary": "..." }` |
| `escalated.agent.ai.rewrite` | `POST /support/agent/ai/rewrite` `{ text, action, language? }` | `{ "text": "..." }` |

`:id` is the ticket reference or id. `action`: `improve`, `shorten`, `formal`,
`friendly`, `proofread` or `translate` (needs `language`, up to 60
characters). `text` is up to 10,000 characters; invalid input answers 422
`{ message, errors }`.

Errors: 404 while AI assist or the feature is off, 429 with `Retry-After` over
the per-agent limit, 422 `{ message }` when the provider fails (the message is
safe to show; the API key is removed from it) or no connection is active.

The agent ticket page (`Escalated/Agent/TicketShow`) gets an `ai` prop:
`{ enabled: true, features: { suggest_reply, summarize, rewrite } }`, or `nil`
while AI assist is off or has no active connection.

## Admin endpoints

Under the admin prefix, behind `require_admin!`. With roles & permissions on,
the page and the usage log need `settings.view`; everything else, including
Test connection and Fetch models, needs `settings.manage`.

| Route name | Request |
| --- | --- |
| `escalated.admin.settings.ai` | `GET /support/admin/settings/ai` renders `Escalated/Admin/Settings/AiAssist` with `settings`, `connections`, `drivers`, `usage` |
| `escalated.admin.settings.ai.update` | `POST .../settings/ai` |
| `escalated.admin.settings.ai.connections.store` | `POST .../settings/ai/connections` |
| `escalated.admin.settings.ai.connections.update` | `PUT .../settings/ai/connections/:id` (`clear_api_key` removes the key) |
| `escalated.admin.settings.ai.connections.destroy` | `DELETE .../settings/ai/connections/:id` |
| `escalated.admin.settings.ai.test` | `POST .../settings/ai/test` returns `{ ok, message, model? }` |
| `escalated.admin.settings.ai.models` | `POST .../settings/ai/models` returns `{ models }` |
| `escalated.admin.settings.ai.usage` | `GET .../settings/ai/usage` returns `{ data }` |

Test connection sends "Answer with the single word OK." and is not logged.

## Usage log

Every agent request is logged in `{prefix}ai_requests`: when, agent, ticket,
feature, connection, model, input and output tokens, duration, status and the
error. The prompt and answer are stored only when `ai_log_content` is on, and
then sealed. The admin page shows the last 100 rows and never the text.
Nothing prunes this table yet; delete old rows yourself if you need to.
