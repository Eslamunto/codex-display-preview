# Optional always-on Live broker

Choose this option only if the owner approves Cloudflare as a host, the specific account and hostname, the handling of connection metadata, and potential charges. The default configuration has no public route, preview URLs or credentials. You can continue using the [paired Mac or a private Node host](../../docs/live.md) without Cloudflare.

The Worker authorizes a new Live session while the Mac sleeps. A Codex task still requires a reachable Mac. The iPhone sends its WebRTC offer to the Worker over HTTPS. The Worker exchanges the offer with OpenAI and returns just the answer. Voice and optional camera frames then travel between the iPhone and OpenAI. An offer can include network addresses and device capabilities.

## Verify locally

Use Node.js 22.19 or later. From the repository root, run the following.

```sh
cd live/worker
npm ci --ignore-scripts --no-fund --no-audit
npm test
WRANGLER_SEND_METRICS=false npm run check
```

Installation requires registry access. The tests run the Worker in Miniflare with synthetic credentials, a local SQLite Durable Object and an intercepted upstream. They exercise authentication, simultaneous offers, replay after restarting, token rotation, daily quota, malformed requests and upstream failures. The final command builds a local bundle in dry-run mode. These checks neither provision a cloud service nor initiate a Live session.

## Deploy only after choosing a host and account

1. Review [Workers pricing](https://developers.cloudflare.com/workers/platform/pricing/) and [Durable Objects pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/). Choose a dedicated Worker name. Choose a hostname you control or opt into a public workers.dev address. Use one deployment for this owner. Another Worker name would give you a separate quota.
2. In `live/worker`, run `cp wrangler.jsonc wrangler.local.jsonc` and edit the ignored copy. Set `name` and optionally `account_id`. Keep `preview_urls` and observability disabled. For a [custom domain](https://developers.cloudflare.com/workers/configuration/routing/custom-domains/), set `"routes": [{"pattern":"voice.example.org","custom_domain":true}]` using a dedicated hostname in your Cloudflare zone. For workers.dev, set `"workers_dev": true` instead. Both choices can make the HTTPS endpoint internet-reachable. Keep request tracing and payload logging disabled.
3. Set `vars.LIVE_DAILY_STARTS` to a string from `"1"` to `"100"`. The default is 12 accepted offers per UTC day. Use a separate OpenAI project with access to GPT-Live-1.2 and configure provider-side spending controls. The app's five-minute timer cannot enforce a hard spending limit on a stolen device token.
4. Prepare a temporary owner-readable secret file outside the repository, with mode `0600` and exactly two entries in dotenv format. Use a project key for `OPENAI_API_KEY` and a separate random value for `LIVE_DEVICE_TOKEN` such as 32 cryptographically random bytes encoded as hex. Keep a protected copy in a password manager. Never upload the Mac's complete environment, put secrets in the Wrangler config or paste them into command arguments.
5. Authenticate Wrangler with the selected account. Confirm the account with `npx wrangler whoami`. From `live/worker`, deploy the Worker and the two [secret bindings](https://developers.cloudflare.com/workers/wrangler/commands/workers/) together. Replace the path below with the private file path.

```sh
npx wrangler deploy --config wrangler.local.jsonc --secrets-file /absolute/private/path/live.env
```

6. Remove the temporary file. Confirm `GET https://<your-host>/health` returns `{"status":"ok"}` and an unauthenticated `POST /v1/session` returns 401. This checks configuration and the public access boundary without an OpenAI call. Add Cloudflare edge rate limits if you expose a public hostname. Worker traffic can incur charges even for rejected requests.
7. On the iPhone, open **Settings → Live voice and video**, disable the paired Mac option and enter the HTTPS origin with no path and the Live device token. Only a real, user-started call verifies provider access and may incur usage fees. Check a fresh call on cellular with the Mac asleep, then verify that no Mac task starts until the Mac reconnects.

## Limits, retention and revocation

A single [SQLite-backed Durable Object](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/) reserves each accepted offer before contacting OpenAI. It enforces a five-second cooldown, a daily counter and a 24-hour replay window across UTC midnight, token rotations and cold starts. Failed upstream attempts consume a slot. A duplicate, a burst or a full quota returns 429. If the quota service is unavailable, creation fails closed.

The object keeps the date, count, cooldown and SHA-256 digests derived from the WebRTC fingerprint and ICE username fragments, with expiry times. An alarm removes expired records. The application stores no raw SDP, transcripts, images or audio there. Hosting metadata, backups and provider retention may follow separate policies. Replay detection limits reuse of an offer. Possession of the bearer token still allows someone to create different offers.

Rotate the device token with `npx wrangler secret put LIVE_DEVICE_TOKEN --config wrangler.local.jsonc` using the interactive prompt. Reconnect the phone with the new token. Existing calls may continue until closed. To stop new calls, remove the route or disable the Worker. Revoke a compromised OpenAI key in the provider dashboard. Keep the object binding and migration intact across redeployments.
