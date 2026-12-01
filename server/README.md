# Oscuru's server

Credits for the assistant, bought in the app, and the assistant's requests, passed on to Cloudflare's AI Gateway as
they come. One Cloudflare Worker (`oscuru-server`) with a small D1 database. It does not open the requests: it
checks who is asking and that they have credit, streams the request to the gateway and the answer back, and then
charges what the gateway logged the answer as costing. The app is the source of truth for everything else: photos,
conversations and the usage record never leave the phone except as the requests themselves.

```
Oscuru ── app transaction (Apple-signed) ──▶ Worker ──▶ AI Gateway ──▶ the model the server names (GPT-6.2 Sol)
  │                                            │ credit left? otherwise 402
  │                                            │ the request and the answer streamed through, unopened
  │                                            │ charges what the gateway logged the answer as costing
  └── StoreKit purchase (Apple-signed) ───────▶ Worker: the pack's credit, once
```

## What Cloudflare does, and what is left to this server

Cloudflare does everything about the models; the server only knows who someone is and what they have left.

| AI Gateway does | How the server uses it |
| --- | --- |
| Retries a failed request (gateway setting), and routes between models (dynamic routes) | Not routes, for now: through one, OpenAI refuses requests with tools or pictures (below). The server names the model itself (`MODEL`); changing it is a deploy, not an app release |
| Takes one OpenAI Chat Completions shape for every provider and turns it into each provider's own | The app speaks only that shape |
| Holds the providers' keys (BYOK), or bills the providers itself (Unified Billing) | No provider keys anywhere in the code |
| Prices every request at the live price of the model that answered, and logs it with its `cost` | The server charges that figure; it keeps no prices |
| Marks the start of each request for the providers that cache only what is marked (Claude), so the next step of a conversation reads it from the provider's cache; OpenAI caches by itself | The app asks for it on every request: `prompt_cache_options: { mode: "implicit" }` |
| Spend per account, anomalies, requests, tokens (User Insights, analytics) | Every request is tagged `account` |

| Only the server can do | Why not Cloudflare |
| --- | --- |
| Know who someone is, from the app transaction Apple signs | Cloudflare knows nothing of App Store buyers (Access is for people signing in to an organization) |
| Count what they bought and what Apple refunded | Apple's data |
| Keep a balance: what was bought, less refunds, less what Cloudflare said each request cost | Spend limits are budgets per time window (so much per day, per month), one amount for everyone a rule covers, with nothing to read what is left. Credit that adds up pack by pack and never expires is not one |

What Cloudflare has that the server leaves out, and why:

- **Spend limits.** Besides not being a balance (above), they would stop the assistant for cost, and only the
  person, or their credit running out, stops it (`AGENTS.md`). If Oscuru ever sold a monthly allowance instead of
  packs (an App Store subscription), a spend limit split by `account` would be all the metering there is, and this
  server would need neither D1 nor the logs: that is how Ragiuneri's server works.
- **Auto Router** (`cloudflare/auto`) picks a model for each request by cost; the assistant needs one that writes
  good scripts every time, which the server's choice pins.
- **OpenTelemetry export** would push each request's cost to the server instead of the server reading it, but it
  sends the whole prompt and answer along (the photos too) and needs a shared secret.
- **The AI binding** (`env.AI.run`) needs no token, but it is for a Worker that writes its own requests: it takes a
  request unpacked, so the Worker would have to unpack every one and pack it again (tens of milliseconds for a
  conversation with many photos, past the Free plan's 10 ms), and wait for all of it before sending any on.
- **Response caching** (every request is different), Guardrails, DLP, Machine Payments (x402, stablecoin wallets),
  and the gateway's Stripe usage events (billing after use, outside the App Store).

## Who someone is

Their Apple ID for this app. StoreKit gives the app an `AppTransaction` signed by Apple, whose `appTransactionId`
is the same for one Apple ID on every device and after reinstalling (and different for each Family Sharing member).
The app sends it as the bearer token with every request; the Worker checks Apple's signature (Apple's own
`@apple/app-store-server-library`, against Apple Root CA G3) and uses that ID as the account. No sign-up, no
passwords, nothing to restore: a new phone with the same Apple ID has the same credits.

## Credits

A pack is a consumable in App Store Connect. What each gives is `PACKS` in `src/apple.ts`, in US dollars of model
use, as Cloudflare prices it (below). The app shows a hundred credits to the dollar.

| Product | Price | Credit |
| --- | --- | --- |
| `com.rudilosso.oscuru.credits.250` | $4.99 | $2.50 (250 credits) |
| `com.rudilosso.oscuru.credits.500` | $9.99 | $5.00 (500 credits) |
| `com.rudilosso.oscuru.credits.1000` | $19.99 | $10.00 (1,000 credits) |

- The app sends every transaction StoreKit gives it to `POST /v1/purchases` and finishes it only once the server has
  recorded it. Apple's server notifications record it too (`ONE_TIME_CHARGE`), so a purchase counts even if the app
  never gets through. Either way it counts once: purchases are keyed by Apple's transaction ID.
- A refund (`REFUND`) takes the credit back, even after it was spent: the balance goes below zero and the assistant
  waits for more. `REFUND_REVERSED` gives it back.
- TestFlight and development builds buy in the sandbox, for free, and get real credit. To stop that, remove the
  sandbox verifier in `src/apple.ts`.
- **Each request is charged what Cloudflare says it cost.** The server keeps no prices. AI Gateway logs every request
  with its `cost`, worked out from the tokens the answer reports (the app asks for them,
  `stream_options.include_usage`) at the live prices of the model that answered, the same prices Unified Billing
  charges. Once the answer has ended, the server reads the request's log entry (AI Gateway's Logs API, by the
  `cf-aig-log-id` the response carries) and charges that. The gateway writes the entry a moment after the answer
  ends, so the server asks again for about half a minute. The app gets the charge and the balance left as one last
  line of the stream, `{"type":"charge"}`, if it is known within five seconds; it is charged either way. A request
  Cloudflare logs no cost for (no log ID, or a model it cannot price) is not charged, and the Worker logs it as an
  error: watch for it when changing the model. Cloudflare calls its cost an estimate from the token counts.
- A request starts while there is any credit, so the last one can take the balance a little below zero. An answer
  the app stops reading is still read to the end, so the model finishes and the gateway logs all of it.

Changing what a pack gives is a change to `PACKS` and to the pack's name in App Store Connect. A new pack is a new
consumable named `com.rudilosso.oscuru.credits.<credits>`, a line in `PACKS`, and its ID in the app
(`CreditPack.ids` in `ios/App/Sources/Model/Credits.swift`).

## What goes through

`POST /v1/chat/completions` takes the OpenAI Chat Completions shape, which AI Gateway takes for every provider, and
passes it on to Cloudflare's chat completions endpoint (`/ai/v1/chat/completions`) without opening it. The app
writes the whole request (`ChatRequest.json` in `OscuruServer.swift`):

- as the model, the one the server names in `GET /v1/models` (`MODEL` in `cloudflare.config.ts`, now
  `openai/gpt-6.2-sol`). The app asks for it at launch, after each run and when Settings or Credits opens, so changing
  it is a deploy, never an app release. The person never chooses a model.
- the token counts the gateway prices the answer from (`stream_options.include_usage`), and prompt caching.

The Worker adds what the app cannot be trusted with: the account the request is charged to (`cf-aig-metadata`), the
gateway, Cloudflare's token, and that the gateway keeps what requests hold out of its logs
(`cf-aig-collect-log-payload: false`; it keeps the model, tokens and cost). `CONTEXT_WINDOW` (200,000 tokens) is when
the app summarizes older messages: no more than the model's window, and it keeps requests short
of the long-context prices some models charge.

Not opening requests has a price: the server cannot see what a request asks for. Oscuru's app always names the model
the server gave it.
A copy changed to name another model pays that model's price. Token counts are not a gap: the answer reports them,
and the gateway prices it, even when the request does not ask for them (checked on GPT-6.2 Sol, below).

When the gateway says no, nothing is charged. What only Oscuru can fix (the server's token, a provider key,
Cloudflare's credit, access to a model: 401, 402, 403) reaches the app as "not available right now", with the details
in the Worker's logs, so nobody is told they are out of credits when Oscuru is. A 429 (the gateway's request rate, a
provider's) reaches it as a limit. Anything else, a request the model's provider turns down above all, goes through
with the provider's words.

| Method and path | Purpose |
| --- | --- |
| `GET /v1/models` | The model the server uses and `context_window`: when the app summarizes |
| `POST /v1/chat/completions` | The assistant's requests, streamed, charged to the caller (402 without credit) |
| `GET /v1/balance` | `{ "balance": <US dollars> }` |
| `POST /v1/purchases` | `{ "transaction": <JWS from StoreKit> }`; returns the balance |
| `POST /apple/notifications` | App Store Server Notifications V2 |

Every `/v1` request but `/v1/models` carries `Authorization: Bearer <the app transaction's JWS>`. Errors have one
shape: `{ "type": "error", "error": { "type", "message" } }`.

## Storage

D1 database `oscuru`, two tables the Worker creates itself (`src/store.ts`), amounts in millionths of a dollar:

- `purchases`: Apple's transaction ID, the account, the pack, its credit, sandbox or production, when, and when it
  was refunded.
- `accounts`: the account and what it has spent.

A balance is what was bought, less refunds, less what was spent. What each account spent on which models, day by
day, is in the gateway's analytics and User Insights (by `account`), so the server keeps no history of its own.

```sh
q() { npx cf d1 query ea3414bc-383f-4a98-82dd-472746eb19f4 --sql "$1"; }
q "SELECT account, SUM(credit) / 1e6 AS bought FROM purchases WHERE refunded_at IS NULL GROUP BY account"
q "SELECT id, spent / 1e6 AS spent FROM accounts ORDER BY updated_at DESC LIMIT 20"
q "SELECT (SELECT SUM(credit) FROM purchases WHERE refunded_at IS NULL) / 1e6 - (SELECT SUM(spent) FROM accounts) / 1e6 AS owed"
# A goodwill credit is a purchase of our own:
q "INSERT INTO purchases VALUES ('gift-1', '<account>', 'gift', 1000000, 'Production', strftime('%s','now') * 1000, NULL)"
```

## Setting it up

Everything runs from `server/` with the `cf` CLI (`npm install` first; `npx cf auth login` once). The Workers Free
plan is enough: the Worker does not open requests, so each takes about a millisecond of CPU whatever its photos; its
limit to watch is 100,000 requests a day (each step of the assistant is one).

1. **AI Gateway** `oscuru`, in the dashboard (**AI > AI Gateway**) or with `cf ai-gateway`. Authentication is on for
   new gateways, and so are logs: keep them on, the cost is read from them. How the providers are paid:
   - **Provider keys (BYOK)**, under the gateway's **Provider Keys**, with the alias `default`: OpenAI's for GPT
     (the model in use), and Anthropic's too if the server ever names Claude. The providers bill Oscuru directly, with no limit on requests from Cloudflare and no
     fee. Ragiuneri pays this way.
   - **Unified Billing**: credits loaded into the Cloudflare account, which pays the providers (5% on top of what is
     loaded). Cloudflare serves at most 200 such requests a minute per gateway: fine for testing, not for a launch.
     When the credit runs out, requests fail (the app says the assistant is unavailable).
2. **The model**: `MODEL` in `cloudflare.config.ts`. The gateway also has a dynamic route `oscuru` (GPT-6.2 Sol alone),
   unused for now: through it OpenAI refuses requests with tools or pictures (below). Retries, if wanted, are a gateway
   setting.
3. **The Worker's token**: a Cloudflare API token that may call models (Workers AI: Read, AI Gateway: Run) and read
   the gateway's logs (AI Gateway: Read), as the Worker's secret `CF_API_TOKEN`. The one in use is the account token
   "oscuru-server: models and AI Gateway logs"; a new one goes in with `npx cf workers secrets update`. A first deploy
   needs it up front: `npx cf deploy --secrets-file <file with CF_API_TOKEN=...>`.
4. **Deploy**: `npx cf deploy`. The first deploy created the D1 database `oscuru` (its ID is pinned in
   `cloudflare.config.ts`) and the custom domain `api.oscuru.com` on the `oscuru.com` zone, which the app calls
   (`OscuruServer.base`).
5. **App Store Connect**: the three consumables above, and under **App Information > App Store Server
   Notifications**, Version 2 for both Production and Sandbox: `https://api.oscuru.com/apple/notifications`.

`.github/workflows/server.yml` deploys on every change to `server/` on main once the repository has the secrets
`CLOUDFLARE_API_TOKEN` (Workers Scripts: Edit, D1: Edit) and `CLOUDFLARE_ACCOUNT_ID`.

## Working on it

```sh
npm ci
npm run check && npm test                       # types; reading the logged cost, the gateway's errors, purchases
npx cf dev --mode test --port 8787              # trusts test/apple-test-ca, passes model requests on to port 8788
node test/e2e.mjs http://127.0.0.1:8787         # runs a fake Cloudflare API (chat completions and logs) on 8788 and walks everything above
```

CI runs all of it on every push (`Server tests` in `.github/workflows/ci.yml`). The test mode signs fake App Store
data with a test-only certificate chain; deployed, the Worker trusts Apple's alone.

## Checked on the live gateway

On 1 December 2026, with GPT-6.2 Sol and Oscuru's OpenAI key (requests tagged `deploy-check`):

- The answer comes as OpenAI Chat Completions chunks ending in `[DONE]`, and the response carries `cf-aig-log-id`.
- The log entry is there as soon as the answer has ended, with the cost (a 3,000-token request: $0.0075), the
  account, `byok: default` (paid with Oscuru's key) and no request or answer body.
- Prompt caching: the next request with the same start read 2,973 of its 2,986 tokens from the cache
  (`usage.prompt_tokens_details.cached_tokens`) and cost $0.0004, a twentieth. The first one wrote it
  (`cache_write_tokens`), at a little more than the normal price.
- A request that asks for no token counts still gets them, and its log has a cost.
- Through the dynamic route `dynamic/oscuru`, any request with tools or a picture is refused: 400, "Model execution
  failed (Error)", code 7003, while text alone goes through. The same requests naming `openai/gpt-6.2-sol` directly
  go through, and the model calls `execute_edit_script`. So the server names the model directly.
- The Worker's own token works: a request from the app (build 59) reached the provider through it.

## Not done yet

- Apple's `CONSUMPTION_REQUEST` (asking how much of a refunded pack was used) is acknowledged and not answered.
