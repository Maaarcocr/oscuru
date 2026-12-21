# Oscuru's server

Credits for the assistant, bought in the app, and the assistant's requests, passed on to Cloudflare's AI Gateway.
One Cloudflare Worker (`oscuru-server`) with a small D1 database. It does not open the requests: it checks who is
asking and that they have credit, puts in front of the request what is the server's to decide (the model above
all), streams it to the gateway and the answer back, and then charges what the gateway logged the answer as
costing. The app is the source of truth for everything else: photos, conversations and the usage record never leave
the phone except as the requests themselves.

```
Oscuru ── app transaction (Apple-signed) ──▶ Worker ──▶ AI Gateway ──▶ the model the gateway's alias names
  │                                            │ credit left? otherwise 402
  │                                            │ the model and settings put in front; the rest streamed, unopened
  │                                            │ charges what the gateway logged the answer as costing
  └── StoreKit purchase (Apple-signed) ───────▶ Worker: the pack's credit, once
```

## What Cloudflare does, and what is left to this server

Cloudflare does everything about the models; the server only knows who someone is and what they have left.

| AI Gateway does | How the server uses it |
| --- | --- |
| Gives a model, or a set of models with an order or a router to pick from them, one name (a model alias) | Every request names the alias `custom/oscuru` (`MODEL`, put in by the server). Which model answers is changed in the gateway's dashboard: no deploy, no app release, nothing for the person to do |
| Takes OpenAI's Responses format for every provider's models and turns it into each provider's own | The app speaks only that format |
| Holds the providers' keys (BYOK), or bills the providers itself (Unified Billing) | No provider keys anywhere in the code |
| Prices every request at the live price of the model that answered, and logs it with its `cost` | The server charges that figure; it keeps no prices |
| Passes on the provider's prompt caching (and marks what to cache for the providers that need it marked, Claude) | The server asks for it on every request (`prompt_cache_options`); each step of a conversation reads the steps before it from the cache |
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
- **Auto Router** (`cloudflare/auto`) picks a model for each request by cost; for now the assistant has one model
  that writes good scripts every time. To route between models later, give the alias several and set it to smart
  routing, or put `cloudflare/auto` in `MODEL`: either way the app does not change.
- **Dynamic routes** send a request on in the Chat Completions format, in which OpenAI does not let GPT-6.2 Sol
  call tools (below). An alias does what a route was wanted for.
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

A new Apple ID starts with some credit, so the assistant can be tried before buying: `STARTING_CREDITS` in
`cloudflare.config.ts`, now 100 ($1 of model use). The first time the server sees an Apple ID new to Oscuru (its
first `/v1` request, with nothing bought and nothing spent), it records that credit as a purchase of Oscuru's own:
`start-<account>`, product `start`, with the app transaction's environment (Production for the App Store, Sandbox
for TestFlight). An Apple ID Oscuru already knew, from before there was a starting credit, gets none. It is given
once, so a new device or a reinstall brings none, and it keeps the amount it was given with: a new amount is for the
Apple IDs that arrive after it is deployed, which is how amounts are compared (Storage, below). It costs Oscuru only
what is spent of it.

| Product | Price | Credit |
| --- | --- | --- |
| `com.rudilosso.oscuru.credits.250` | $4.99 | $2.50 (250 credits) |
| `com.rudilosso.oscuru.credits.500` | $9.99 | $5.00 (500 credits) |
| `com.rudilosso.oscuru.credits.1000` | $19.99 | $10.00 (1,000 credits) |

What a pack leaves is what Apple pays for it less what its model use costs. Apple pays the price less the VAT or
sales tax it pays (its automatic prices outside the US are higher to cover it: €5.99 for $4.99) and its commission:
30%, 26% in the EU, 15% for members of the App Store Small Business Program, which a developer joins by applying.
Cloudflare adds 5% to the credit that pays for the model (Unified Billing), and VAT on its invoice where it charges
it. `scripts/asc.py prices` puts each pack's proceeds in every territory beside its model use with that 5%
(`docs/app-store.md`, Putting it in): run it after changing a pack or a price.

- The app sends every transaction StoreKit gives it to `POST /v1/purchases` and finishes it only once the server has
  recorded it. Apple's server notifications record it too (`ONE_TIME_CHARGE`), so a purchase counts even if the app
  never gets through. Either way it counts once: purchases are keyed by Apple's transaction ID.
- A refund (`REFUND`) takes the credit back, even after it was spent: the balance goes below zero and the assistant
  waits for more. `REFUND_REVERSED` gives it back.
- TestFlight and development builds buy in the sandbox, for free, and get real credit. To stop that, remove the
  sandbox verifier in `src/apple.ts`.
- **Each request is charged what Cloudflare says it cost.** The server keeps no prices. AI Gateway logs every request
  with its `cost`, worked out from the tokens the answer reports at the live prices of the model that answered,
  the same prices Unified Billing charges. Once the answer has ended, the server reads the request's log entry (AI Gateway's Logs API, by the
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

## Android: Google accounts and Google Play

The Android app has no Apple ID, and Google Play gives an app no stable ID for a person that survives a new phone, so
on Android someone is their **Google account**: they tap Sign in with Google once (Credential Manager in the app),
and the app sends the ID token Google signed to `POST /v1/google/session`. The Worker checks it (RS256 against
Google's current certificates, issuer, audience `GOOGLE_CLIENT_ID`, times) and answers a session token of its own,
`oscuru-session.<32 random bytes>`, which the app keeps and sends as its bearer token from then on; D1 keeps only its
hash (`sessions`). The account is `google:<sub>`, Google's ID for the person, the same on every phone. A new Google
account gets the same starting credit as a new Apple ID (`start-google:<sub>`, environment `Google`). Google accounts
and Apple IDs are separate accounts with separate credits.

Packs are the same product IDs, as one-time products in Play Console. The app starts each purchase naming the buyer
as the SHA-256 of their account (Play's obfuscated account ID, so Play's records name no one), then sends the purchase
token to `POST /v1/purchases`. The Worker asks the Play Developer API for that purchase (`purchases.productsv2`), and
counts it if it is paid for, is one of the packs and names this account; it is kept as `play-<order ID>`, so it
counts once. The app consumes it once the server has answered, and sends any it has not consumed again at launch.
Play's license testers buy for free and get real credit (environment `Play test`), as TestFlight does. Every hour
(the Worker's cron trigger) the Worker reads Play's voided purchases of the last two days, and a refund or chargeback
takes its credit back.

Until Google is set up, `/v1/google/session` and Play purchases answer 503 and the hourly check does nothing.

## What goes through

`POST /v1/responses` takes OpenAI's Responses format and passes it on to Cloudflare's endpoint for it
(`/ai/v1/responses`), which takes that format for every provider's models. The app writes the conversation and its
tool (`ChatRequest.json` in `OscuruServer.swift`): `input`, `tools`, `tool_choice`, `parallel_tool_calls`,
`stream`. It names no model.

The Worker puts in front what is the server's to decide (`settings` in `src/chat.ts`), without opening the rest:
the request's opening brace becomes `{"model":…,…,`, and everything after it streams through as it came.

- `model`: `MODEL` in `cloudflare.config.ts`, the gateway's alias `custom/oscuru`. Which model the alias means is set
  in the gateway's dashboard (**Routing**): now GPT-6.2 Sol alone. Several models there are tried in order, or picked
  between by Cloudflare's router (smart routing). Any name the gateway knows works in `MODEL` too
  (`openai/gpt-6.2-sol`, `cloudflare/auto`). None of it needs an app release.
- `store: false` and `include: ["reasoning.encrypted_content"]`: the provider keeps nothing of the conversation, so
  the model's reasoning comes back sealed and the app sends it again with the next step.
- `prompt_cache_options`: the provider caches what a request starts with. The app sends its instructions as the
  first message, which is what gets cached: OpenAI does not cache a request's separate `instructions` field.

It also adds what the app cannot be trusted with: the account the request is charged to (`cf-aig-metadata`), the
gateway, Cloudflare's token, and that the gateway keeps what requests hold out of its logs
(`cf-aig-collect-log-payload: false`; it keeps the model, tokens and cost).

Not opening requests has a price: the server cannot see what one asks for. A changed copy of the app could send a
`model` of its own further on in the request, and pay that model's price out of its own credit. Token counts are
not a gap: every answer reports them, and the gateway prices it.

When the gateway says no, nothing is charged. What only Oscuru can fix (the server's token, a provider key,
Cloudflare's credit, access to a model: 401, 402, 403) reaches the app as "not available right now", with the details
in the Worker's logs, so nobody is told they are out of credits when Oscuru is. A 429 (the gateway's request rate, a
provider's) reaches it as a limit. Anything else, a request the model's provider turns down above all, goes through
with the provider's words.

| Method and path | Purpose |
| --- | --- |
| `POST /v1/responses` | The assistant's requests, streamed, charged to the caller (402 without credit) |
| `GET /v1/balance` | `{ "balance": <US dollars> }` |
| `POST /v1/purchases` | `{ "transaction": <JWS from StoreKit> }`; returns the balance |
| `POST /apple/notifications` | App Store Server Notifications V2 |

Every `/v1` request carries `Authorization: Bearer <the app transaction's JWS>`. Errors have one
shape: `{ "type": "error", "error": { "type", "message" } }`.

## Storage

D1 database `oscuru`, three tables the Worker creates itself (`src/store.ts`), amounts in millionths of a dollar:

- `purchases`: Apple's transaction ID (or `play-<order ID>`), the account, the pack, its credit, sandbox or production, when, and when it
  was refunded. Credit Oscuru gives is a purchase of its own: the starting credit (`start-<account>`), and any
  given by hand (below).
- `accounts`: the account and what it has spent.
- `sessions`: Android's sign-ins: the hash of each session token and its Google account.

A balance is what was bought or given, less refunds, less what was spent. What each account spent on which models,
day by day, is in the gateway's analytics and User Insights (by `account`), so the server keeps no history of its
own.

```sh
q() { npx cf d1 query ea3414bc-383f-4a98-82dd-472746eb19f4 --sql "$1"; }
q "SELECT account, SUM(credit) / 1e6 AS bought FROM purchases WHERE refunded_at IS NULL AND product LIKE 'com.rudilosso.oscuru.credits.%' GROUP BY account"
q "SELECT id, spent / 1e6 AS spent FROM accounts ORDER BY updated_at DESC LIMIT 20"
q "SELECT (SELECT SUM(credit) FROM purchases WHERE refunded_at IS NULL) / 1e6 - (SELECT SUM(spent) FROM accounts) / 1e6 AS owed"
# Starting credits compared: for each amount given, on the App Store or TestFlight, how many Apple IDs got it, how much
# of it they spent (counted as spent before anything bought), and how many went on to buy a pack.
q "SELECT s.credit / 10000 AS starting_credits, s.environment, COUNT(*) AS apple_ids, SUM(MIN(COALESCE(a.spent, 0), s.credit)) / 1e6 AS starting_spent, SUM(EXISTS (SELECT 1 FROM purchases p WHERE p.account = s.account AND p.product LIKE 'com.rudilosso.oscuru.credits.%' AND p.refunded_at IS NULL)) AS bought_a_pack FROM purchases s LEFT JOIN accounts a ON a.id = s.account WHERE s.product = 'start' GROUP BY s.credit, s.environment"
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
2. **The model**: in the gateway, **Routing**, a model alias named `oscuru` (requests call it `custom/oscuru`): the
   model to use, and any to fall back to. Now GPT-6.2 Sol alone. Change it there whenever.
3. **The Worker's token**: a Cloudflare API token that may call models (Workers AI: Read, AI Gateway: Run) and read
   the gateway's logs (AI Gateway: Read), as the Worker's secret `CF_API_TOKEN`. The one in use is the account token
   "oscuru-server: models and AI Gateway logs"; a new one goes in with `npx cf workers secrets update`. A first deploy
   needs it up front: `npx cf deploy --secrets-file <file with CF_API_TOKEN=...>`.
4. **Deploy**: `npx cf deploy`. The first deploy created the D1 database `oscuru` (its ID is pinned in
   `cloudflare.config.ts`) and the custom domain `api.oscuru.com` on the `oscuru.com` zone, which the app calls
   (`OscuruServer.base`).
5. **App Store Connect**: the three consumables above, and under **App Information > App Store Server
   Notifications**, Version 2 for both Production and Sandbox: `https://api.oscuru.com/apple/notifications`.

6. **Android** (Google sign-in and Play), once the app is in Play Console with package `com.rudilosso.oscuru`:
   - In Google Cloud (one project for Oscuru), **Google Auth Platform**: the consent screen (External, app name,
     support email, `oscuru.com` as the domain; only the basic `openid` and profile scopes, so no verification), then
     two OAuth clients: **Android**, package `com.rudilosso.oscuru` with the SHA-1 of Play's app signing key (Play
     Console, **Test and release > App integrity**), plus one for the upload or debug key to test sideloaded builds;
     and **Web application**, whose client ID goes in `GOOGLE_CLIENT_ID` (`cloudflare.config.ts`) and in the app.
   - In the same project, enable the **Google Play Android Developer API** and make a service account with a JSON
     key. In Play Console, **Users and permissions**, invite its email with **View financial data, orders and
     cancellation survey responses** and **Manage orders and subscriptions**. Put the key in the Worker:
     `npx cf workers secrets update PLAY_SERVICE_ACCOUNT` (the whole JSON). It is not declared in the config, so a
     deploy never waits for it.
   - In Play Console, **Monetize with Play > Products > One-time products**: the three packs, with the App Store's
     product IDs and prices. **License testing**: the Google accounts that may buy for free.

`.github/workflows/server.yml` deploys on every change to `server/` on main once the repository has the secrets
`CLOUDFLARE_API_TOKEN` (Workers Scripts: Edit, D1: Edit) and `CLOUDFLARE_ACCOUNT_ID`.

## Working on it

```sh
npm ci
npm run check && npm test                       # types; reading the logged cost, the gateway's errors, purchases
npx cf dev --mode test --port 8787              # trusts test/apple-test-ca, passes model requests (and Google's) on to port 8788
node test/e2e.mjs http://127.0.0.1:8787         # runs a fake Cloudflare API (the Responses endpoint and logs) on 8788 and walks everything above
```

CI runs all of it on every push (`Server tests` in `.github/workflows/ci.yml`). The test mode signs fake App Store
data with a test-only certificate chain; deployed, the Worker trusts Apple's alone.

## Checked on the live gateway

On 1 December 2026, with GPT-6.2 Sol and Oscuru's OpenAI key (requests tagged `deploy-check`).

What the assistant's requests need, and where they get it:

| | Tools | Pictures | Prompt cache |
| --- | --- | --- | --- |
| Responses format, by the alias or the model's name (`/ai/v1/responses`): **what the server uses** | yes | yes | yes |
| Chat Completions format, by the alias or the model's name (`/ai/v1/chat/completions`) | yes | yes | no |
| Chat Completions format through a dynamic route | no | no | yes (text alone) |

- **OpenAI lets GPT-6.2 Sol call tools only in the Responses format.** Asked in Chat Completions, OpenAI itself
  answers: "Function tools with reasoning_effort are not supported for gpt-6.2-sol in /v1/chat/completions. To use
  function tools, use /v1/responses". A dynamic route sends requests on in that format, so tools fail there (the
  gateway's REST endpoint shows only "Model execution failed"). Named by alias or by name, the gateway turns a Chat
  Completions request into a Responses one, so tools work, but nothing is read from the cache: the instructions land
  in OpenAI's `instructions` field, which it does not cache, and the rest is written to the cache on every request
  and never read.
- **In the Responses format everything works.** The app's own requests, written by its own code from a transcript
  on disk as the assistant writes them and sent as the server sends them (its instructions and a picture, 13,368
  tokens; its tool): the model wrote a script; the step after it (the script's report, the pictures before and
  after) read 13,365 of 13,540 tokens from the cache and cost $0.0019 where the first cost $0.034; a second
  instruction read 13,537 of 13,574 ($0.0016). What the model returned (a sealed reasoning item, the call, its
  words) goes back unchanged and is accepted with nothing stored on OpenAI's side.
- Answers come as the Responses format's events (`response.output_item.done`, `response.completed` with the token
  counts), and the response carries `cf-aig-log-id`.
- The log entry is there as soon as the answer has ended, with the cost, the account, `byok: default` (paid with
  Oscuru's key) and no request or answer body.
- The Worker's own token works: requests from the app on TestFlight reached the provider through it.

Not checked: models other than OpenAI's through the same format (Cloudflare documents it for Claude; the gateway
has no Anthropic key yet).

## Not done yet

- Apple's `CONSUMPTION_REQUEST` (asking how much of a refunded pack was used) is acknowledged and not answered.
