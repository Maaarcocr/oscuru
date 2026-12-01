# Oscuru's server

Credits for the assistant, bought in the app, and the assistant's requests to the model the server chooses. One
Cloudflare Worker (`oscuru-server`) with a small D1 database, in front of Cloudflare's AI Gateway, which it reaches
through the Worker's AI binding: signed in as Oscuru's Cloudflare account, with no API token to make, store or
rotate. The app is the source of truth for everything else: photos, conversations and the usage record never leave
the phone except as the requests themselves.

```
Oscuru ── app transaction (Apple-signed) ──▶ Worker ──▶ AI binding ──▶ AI Gateway ──▶ GPT, Claude, …
  │                                            │ credit left? otherwise 402
  │                                            │ the model: the server's choice, never the app's
  │                                            │ charges what the gateway logged the answer as costing
  └── StoreKit purchase (Apple-signed) ───────▶ Worker: the pack's credit, once
```

## What Cloudflare does, and what is left to this server

Cloudflare does everything about the models; the server only knows who someone is and what they have left.

| AI Gateway does | How the server uses it |
| --- | --- |
| Chooses the model, falls back to another, retries, times out, splits traffic between models (a dynamic route) | `MODEL` is the route `dynamic/oscuru`; changing models is a change in the dashboard, not a deploy |
| Takes one OpenAI Chat Completions shape for every provider and turns it into each provider's own | The app speaks only that shape |
| Holds the providers' keys (BYOK), or bills the providers itself (Unified Billing) | No provider keys anywhere in the code |
| Prices every request at the live price of the model that answered, and logs it with its `cost` | The server charges that figure; it keeps no prices |
| Marks the start of each request for the providers that cache only what is marked (Claude), so the next step of a conversation reads it from the provider's cache; OpenAI caches by itself | `prompt_cache_options: { mode: "implicit" }` on every request |
| Spend per account, anomalies, requests, tokens (User Insights, analytics) | Every request is tagged `account` |
| Signs a Worker in as the account | The AI binding: no token |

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
  good scripts every time, which the route pins.
- **OpenTelemetry export** would push each request's cost to the server instead of the server reading it, but it
  sends the whole prompt and answer along (the photos too) and needs a shared secret.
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
  with its `cost`, worked out from the tokens the answer reports (the server asks for them,
  `stream_options.include_usage`) at the live prices of the model that answered, the same prices Unified Billing
  charges. Once the answer has ended, the server reads the request's log entry (the binding's `getLog`, by the
  `cf-aig-log-id` the response carries) and charges that. The gateway writes the entry a moment after the answer
  ends, so the server asks again for about half a minute. The app gets the charge and the balance left as one last
  line of the stream, `{"type":"charge"}`, if it is known within five seconds; it is charged either way. A request
  Cloudflare logs no cost for (no log ID, or a model it cannot price) is not charged, and the Worker logs it as an
  error: watch for it when changing the route. Cloudflare calls its cost an estimate from the token counts.
- A request starts while there is any credit, so the last one can take the balance a little below zero. An answer
  the app stops reading is still read to the end, so the model finishes and the gateway logs all of it.

Changing what a pack gives is a change to `PACKS` and to the pack's name in App Store Connect. A new pack is a new
consumable named `com.rudilosso.oscuru.credits.<credits>`, a line in `PACKS`, and its ID in the app
(`CreditPack.ids` in `ios/App/Sources/Model/Credits.swift`).

## What goes through

`POST /v1/chat/completions` takes the OpenAI Chat Completions shape, which AI Gateway takes for every provider.
**The server chooses the model**, never the app: `MODEL` in `cloudflare.config.ts`, by default the AI Gateway
dynamic route `dynamic/oscuru`. The route is set up in the gateway's dashboard (which model, fallbacks to others, a
share of requests to another), and changing it needs no deploy and no app release. `MODEL` can also name one model
(`openai/gpt-6.2-sol`), but through the binding a single model takes its provider's own shape (Claude's is
Anthropic's Messages), so keep a route, even one with a single model in it. `CONTEXT_WINDOW` (200,000 tokens) is
when the app summarizes older messages: no more than the smallest window the route can pick, and it keeps requests
short of the long-context prices some models charge.

The Worker lets through only messages and the app's own function tools, streamed. Anything else a request could ask
for (another tool, a setting that changes the price) is refused. The gateway is told not to log what requests hold
(`cf-aig-collect-log-payload: false`): it keeps the model, tokens and cost, tagged with the account.

When the gateway says no, nothing is charged. What only Oscuru can fix (Cloudflare's credit for Unified Billing, a
provider key, access to a model: 401, 402, 403) reaches the app as "not available right now", with the details in
the Worker's logs, so nobody is told they are out of credits when Oscuru is. A 429 (the gateway's request rate, a
provider's, or a spend limit if one is ever set) reaches it as a limit. Anything else, a request the model's
provider turns down above all, goes through with the provider's words.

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
q() { npx cf d1 query <the database's ID, from cf d1 list> --sql "$1"; }
q "SELECT account, SUM(credit) / 1e6 AS bought FROM purchases WHERE refunded_at IS NULL GROUP BY account"
q "SELECT id, spent / 1e6 AS spent FROM accounts ORDER BY updated_at DESC LIMIT 20"
q "SELECT (SELECT SUM(credit) FROM purchases WHERE refunded_at IS NULL) / 1e6 - (SELECT SUM(spent) FROM accounts) / 1e6 AS owed"
# A goodwill credit is a purchase of our own:
q "INSERT INTO purchases VALUES ('gift-1', '<account>', 'gift', 1000000, 'Production', strftime('%s','now') * 1000, NULL)"
```

## Setting it up

Everything runs from `server/` with the `cf` CLI (`npm install` first; `npx cf auth login` once). The Worker needs the
Workers Paid plan: reading a request with its pictures (up to about 16 MB) takes more CPU time than the free plan's
10 ms.

1. **AI Gateway** `oscuru`, in the dashboard (**AI > AI Gateway**) or with `cf ai-gateway`. Authentication is on for
   new gateways (the binding is signed in already) and so are logs: keep them on, the cost is read from them. How
   the providers are paid:
   - **Provider keys (BYOK)**, under **Provider Keys**, with the alias `default` (the only one the binding uses):
     the providers bill Oscuru directly, with no limit on requests from Cloudflare and no fee. Cloudflare's
     dynamic-route documentation asks for these.
   - **Unified Billing**: credits loaded into the Cloudflare account, which pays the providers (5% on top of what is
     loaded). Simplest to start, but Cloudflare serves at most 200 Unified Billing requests a minute per gateway,
     and every step of the assistant is a request (a reply can take several): fine for testing, not for a launch.
     When the credit runs out, requests fail (the app says the assistant is unavailable): set up auto top-up.
2. **The route**: in the gateway, **Routing**, a dynamic route named `oscuru`: the model to use (for example
   `openai/gpt-6.2-sol`) and what to fall back to. Deploy it there; change it there whenever.
3. **Deploy**: `npx cf deploy`. The first deploy creates the D1 database `oscuru` (to pin it, put its ID in
   `cloudflare.config.ts`) and the custom domain `api.oscuru.com` on the `oscuru.com` zone, which the app calls
   (`OscuruServer.base`). There are no secrets to set.
4. **App Store Connect**: the three consumables above, and under **App Information > App Store Server
   Notifications**, Version 2 for both Production and Sandbox: `https://api.oscuru.com/apple/notifications`.

`.github/workflows/server.yml` deploys on every change to `server/` on main once the repository has the secrets
`CLOUDFLARE_API_TOKEN` (Workers Scripts: Edit, D1: Edit) and `CLOUDFLARE_ACCOUNT_ID`.

## Working on it

```sh
npm ci
npm run check && npm test                       # types; reading the logged cost, the gateway's errors, purchases
npx cf dev --mode test --port 8787              # trusts test/apple-test-ca; test/worker.ts stands in for the AI binding
node test/e2e.mjs http://127.0.0.1:8787         # runs a fake gateway (model requests and logs) on 8788 and walks everything above
```

CI runs all of it on every push (`Server tests` in `.github/workflows/ci.yml`). The test mode signs fake App Store
data with a test-only certificate chain; deployed, the Worker trusts Apple's alone. `cf dev` without `--mode test`
reaches the real gateway through the binding, and spends real money.

## To check on the first real requests

Cloudflare documents each of these, but not for exactly this path (the binding, a dynamic route, a stream):

- The answer comes as OpenAI Chat Completions chunks, and the response carries `cf-aig-log-id` (the binding itself
  reads that header).
- The gateway's log entry for a request has its cost and no request or answer body (`cf-aig-collect-log-payload`,
  sent as one of the binding's `extraHeaders`).
- Claude reads the start of each request from its cache from the second step of a conversation on:
  `usage.prompt_tokens_details.cached_tokens` in the stream's last chunk.

## Not done yet

- Apple's `CONSUMPTION_REQUEST` (asking how much of a refunded pack was used) is acknowledged and not answered.
