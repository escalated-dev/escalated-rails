# Browser extensions

Install the engine migrations including 075, run them, and use the shared frontend 0.12.14 or later. Enable `api_enabled` and the agent UI for consent. Supply a shared Rails cache with atomic increment and expiration support. Configure the host login path via `route_overrides['login']` if it differs from `/login`. After authentication, return the user to the local `return_to` path, preserving its query parameters.

Use the staff API's `GET /meta` response for the consent URL. Open it with an S256 challenge, random state and the registered HTTPS Chromium callback. Verify the returned state before exchanging the code at `POST /auth/exchange`. Keep tokens and verifiers out of logs. Codes expire in 60 seconds, are consumed on failed verification and can revoke their issued token on replay.

Agents can manage their own extension tokens at `agent/browser-extensions` under the engine mount. An extension disconnects by sending its bearer token to `POST /auth/revoke`.
