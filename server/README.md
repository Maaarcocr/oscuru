# Oscuru's server

Credits for the assistant, bought in the app, and the assistant's requests to the model the server chooses. One
Cloudflare Worker (`oscuru-server`) with a small D1 database, in front of Cloudflare's unified API: one OpenAI-style
chat completions API for every provider's models, through AI Gateway, which holds the provider keys (or bills through
Unified Billing). The app is the source of truth for everything else: photos, conversations and the usage record never
leave the phone except as the requests themselves.

```
Oscuru ── app transaction (Apple-signed) ──▶ Worker ──▶ unified API + AI Gateway ──▶ GPT, Claude, …
  │                                            │ credit left? otherwise 402
  │                                            │ the model: the server's choice, never the app's
  │                                            │ charges what the answer cost when it ends
  └── StoreKit purchase (Apple-signed) ───────▶ Worker: the pack's credit, once
```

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
  charges. Once the answer has ended, the server reads the request's log entry (Logs API, by the `cf-aig-log-id` the
  response carries) and charges that. The gateway writes the entry a moment after the answer ends, so the server
  asks again for about half a minute. The app gets the charge and the balance left as one last line of the stream,
  `{"type":"charge"}`, if it is known within five seconds; it is charged either way. A request Cloudflare logs no
  cost for (no log ID, or a model it cannot price) is not charged, and the Worker logs it as an error: watch for it
  when changing the route. Cloudflare calls its cost an estimate from the token counts.
- A request starts while there is any credit, so the last one can take the balance a little below zero. An answer
  the app stops reading is still read to the end, so the model finishes and the gateway logs all of it.

Changing what a pack gives is a change to `PACKS` and to the pack's name in App Store Connect. A new pack is a new
consumable named `com.rudilosso.oscuru.credits.<credits>`, a line in `PACKS`, and its ID in the app
(`CreditPack.ids` in `ios/App/Sources/Model/Credits.swift`).

## What goes through

`POST /v1/chat/completions` takes the OpenAI Chat Completions shape, the one shape Cloudflare's unified API takes for
every provider. **The server chooses the model**, never the app: `MODEL` in `cloudflare.config.ts`, by default the AI
Gateway dynamic route `dynamic/oscuru`. The route is set up in the gateway's dashboard (which model, fallbacks to
others, a share of requests to another, budgets), and changing it needs no deploy and no app release. `MODEL` can also
name one model (`openai/gpt-6.2-sol`, `anthropic/claude-sonnet-5.5`). `CONTEXT_WINDOW` (200,000 tokens) is when the
app summarizes older messages: no more than the smallest window the route can pick, and it keeps requests short of the
long-context prices some models charge.

The Worker lets through only messages and the app's own function tools, streamed. Anything else a request could ask
for (another tool, a setting that changes the price) is refused. The gateway is told not to log what
requests hold (`cf-aig-collect-log-payload: false`): it keeps the model, tokens and cost, tagged with the account.

What Cloudflare's documentation does not say, and only a real request shows:

- Whether Claude's prompt caching and its tool calls work through the OpenAI-style API (Cloudflare lists Claude in
  Anthropic's own format). OpenAI's models cache by themselves.
- GPT-6.1 Terra calls tools only through OpenAI's Responses API, so it cannot run the assistant's scripts here.
- Whether the unified API's streamed answers carry `cf-aig-log-id` (the glossary lists it as a response header; the
  server also takes `cf-aig-request-id`, the same for a single-step request), and how soon the log has its cost.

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

A balance is what was bought, less refunds, less what was spent.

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

1. **AI Gateway** `oscuru`, in the dashboard (**AI > AI Gateway**) or with `cf ai-gateway`. Add the providers' keys
   under **Provider Keys**, or load credits for Unified Billing and Cloudflare bills the usage (5% on top of what is
   loaded).
2. **The route**: in the gateway, **Routing**, a dynamic route named `oscuru`: the model to use (for example
   `openai/gpt-6.2-sol`) and what to fall back to. Deploy it there; change it there whenever.
3. **The Worker's token**: a Cloudflare API token that may use Workers AI and read AI Gateway (its logs carry each
   request's cost), as the Worker's secret `CF_API_TOKEN`: `npx cf workers secrets update`. Keep the gateway's logs
   on (the default).
4. **Deploy**: `npx cf deploy`. The first deploy creates the D1 database `oscuru` (to pin it, put its ID in
   `cloudflare.config.ts`). The Worker is at `https://oscuru-server.marcocr.workers.dev`, which the app calls
   (`OscuruServer.base`).
5. **App Store Connect**: the three consumables above, and under **App Information > App Store Server
   Notifications**, Version 2 for both Production and Sandbox: `https://oscuru-server.marcocr.workers.dev/apple/notifications`.

`.github/workflows/server.yml` deploys on every change to `server/` on main once the repository has the secrets
`CLOUDFLARE_API_TOKEN` (Workers Scripts: Edit, D1: Edit) and `CLOUDFLARE_ACCOUNT_ID`.

## Working on it

```sh
npm ci
npm run check && npm test                       # types; reading the logged cost, purchases
npx cf dev --mode test --port 8787              # trusts test/apple-test-ca, sends model requests to port 8788
node test/e2e.mjs http://127.0.0.1:8787         # runs a fake Cloudflare API (unified API and logs) on 8788 and walks everything above
```

CI runs all of it on every push (`Server tests` in `.github/workflows/ci.yml`). The test mode signs fake App Store
data with a test-only certificate chain; deployed, the Worker trusts Apple's alone.

## Not done yet

- Apple's `CONSUMPTION_REQUEST` (asking how much of a refunded pack was used) is acknowledged and not answered.
