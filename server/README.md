# Oscuru's server

Credits for the assistant, bought in the app, and the assistant's requests to Claude. One Cloudflare Worker
(`oscuru-server`) with a small D1 database; AI Gateway holds the Anthropic key. The app is the source of truth for
everything else: photos, conversations and the usage record never leave the phone except as the requests
themselves.

```
Oscuru ── app transaction (Apple-signed) ──▶ Worker ──▶ AI Gateway ──▶ Anthropic
  │                                            │ credit left? otherwise 402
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
use at Anthropic's prices (`src/models.ts`). The app shows a hundred credits to the dollar.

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
- Each request is charged at the end, from the token counts Anthropic reports in the stream: input, cache writes
  (1.25× the input price for five minutes, 2× for an hour), cache reads and output. A request starts while there is
  any credit, so the last one can take the balance a little below zero. An answer the app stops reading is still read
  to the end and charged; one cut off before Anthropic's final count is charged its input and about a token per four
  characters written. The app gets one extra event at the end of the stream, `charge`, with what was charged and the
  balance left.

Changing what a pack gives is a change to `PACKS` and to the pack's name in App Store Connect. A new pack is a new
consumable named `com.rudilosso.oscuru.credits.<credits>`, a line in `PACKS`, and its ID in the app
(`CreditPack.ids` in `ios/App/Sources/Model/Credits.swift`).

## What goes through

`POST /v1/messages` is Anthropic's Messages API, passed to AI Gateway unchanged. The Worker lets through only what it
prices: the models in `src/models.ts` (Claude Sonnet 5.5, the default, and Claude Opus 5.5), the app's own tools (no
server tools such as web search, which Anthropic bills separately), no fast mode, and only streamed answers. Of the
beta features only one goes through, `thinking-binding-controls-2026-08-01`, which changes nothing about the price: it
lets Claude's earlier thinking that no longer matches the conversation (after pictures are let go, or a summary) be
dropped instead of failing the request. The gateway is told not to log what requests hold (`cf-aig-collect-log-payload: false`): it keeps
the model, tokens and cost, tagged with the account.

| Method and path | Purpose |
| --- | --- |
| `GET /v1/models` | The models on offer, the default first: id, name, context window, longest answer, price per million tokens |
| `POST /v1/messages` | Anthropic's Messages API, streamed, charged to the caller (402 without credit) |
| `GET /v1/balance` | `{ "balance": <US dollars> }` |
| `POST /v1/purchases` | `{ "transaction": <JWS from StoreKit> }`; returns the balance |
| `POST /apple/notifications` | App Store Server Notifications V2 |

Every `/v1` request but `/v1/models` carries `Authorization: Bearer <the app transaction's JWS>`. Errors have
Anthropic's shape: `{ "type": "error", "error": { "type", "message" } }`.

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

1. **AI Gateway** `oscuru`, in the dashboard (**AI > AI Gateway**) or with `cf ai-gateway`: Authenticated Gateway on.
   Add the Anthropic key under **Provider Keys** (or turn on Unified Billing, and Cloudflare bills the usage).
2. **The gateway's token**: a Cloudflare API token that may only run AI Gateway, as the Worker's secret `AIG_TOKEN`:
   `npx cf workers secrets update`.
3. **Deploy**: `npx cf deploy`. The first deploy creates the D1 database `oscuru` (to pin it, put its ID in
   `cloudflare.config.ts`). The Worker is at `https://oscuru-server.marcocr.workers.dev`, which the app calls
   (`OscuruServer.base`).
4. **App Store Connect**: the three consumables above, and under **App Information > App Store Server
   Notifications**, Version 2 for both Production and Sandbox: `https://oscuru-server.marcocr.workers.dev/apple/notifications`.

`.github/workflows/server.yml` deploys on every change to `server/` on main once the repository has the secrets
`CLOUDFLARE_API_TOKEN` (Workers Scripts: Edit, D1: Edit) and `CLOUDFLARE_ACCOUNT_ID`.

## Working on it

```sh
npm ci
npm run check && npm test                       # types; pricing, metering, purchases
npx cf dev --mode test --port 8787              # trusts test/apple-test-ca, sends model requests to port 8788
node test/e2e.mjs http://127.0.0.1:8787         # runs a fake gateway on 8788 and walks everything above
```

CI runs all of it on every push (`Server tests` in `.github/workflows/ci.yml`). The test mode signs fake App Store
data with a test-only certificate chain; deployed, the Worker trusts Apple's alone.

## Not done yet

- Refusals: Claude can decline a request (`stop_reason: "refusal"`); the app shows it, and the person rephrases or
  picks another model. Anthropic's server-side fallback to another model is not turned on: its retries bill at the
  fallback model's prices, per attempt, which the meter would need to read.
- Apple's `CONSUMPTION_REQUEST` (asking how much of a refunded pack was used) is acknowledged and not answered.
