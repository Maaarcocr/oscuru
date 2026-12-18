import { purchaseFrom, verifyAppTransaction, verifyNotification, verifyTransaction } from "./apple";
import { handleChat } from "./chat";
import {
  googleAccount,
  isGoogleAccount,
  obfuscatedAccount,
  PlayUnavailable,
  playPurchase,
  playTransactionID,
  purchaseFromPlay,
  voidedPurchases,
} from "./google";
import { type Env, error } from "./http";
import {
  balance,
  giveStartingCredit,
  record,
  SESSION_PREFIX,
  sessionAccount,
  setRefunded,
  setRefundedById,
  startingCredit,
  startSession,
} from "./store";

// Oscuru's server: credits for the assistant, bought in the app, and the assistant's requests to the
// model the server names, passed on to AI Gateway as they come. The app is the source of
// truth for everything else; the server keeps only purchases and what each Apple ID has spent (store.ts).
//
// Who someone is: on iPhone, their Apple ID for this app, proven by the app transaction StoreKit gives
// the app (Apple-signed), sent as the bearer token. No accounts, sign-up or passwords: a new Apple ID's
// first request gives it its starting credit (STARTING_CREDITS in cloudflare.config.ts). On Android,
// their Google account: the app signs in with Google once and trades the ID token for a session token
// of the server's, its bearer token from then on (google.ts). A new Google account gets the same
// starting credit. The two are separate accounts.
//
//   POST /v1/responses       the assistant's requests, charged to the caller's credit (chat.ts)
//   GET  /v1/balance         { balance } in US dollars (the app shows a hundred credits to the dollar)
//   POST /v1/purchases       { transaction }: StoreKit's signed transaction, or Google Play's purchase token; a credit pack, counted once
//   POST /v1/google/session  { idToken } from Sign in with Google: { token, account, balance }
//   POST /apple/notifications App Store Server Notifications V2: purchases, refunds, reversed refunds
//   every hour               Google Play's refunds (voided purchases) take their credit back

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const { pathname } = new URL(request.url);
    try {
      switch (`${request.method} ${pathname}`) {
        case "GET /":
          return new Response("Oscuru's server.\n");
        case "POST /apple/notifications":
          return handleNotification(request, env);
        case "POST /v1/google/session":
          return handleGoogleSession(request, env);
        case "POST /v1/responses":
        case "GET /v1/balance":
        case "POST /v1/purchases": {
          const account = await accountOf(request, env);
          if (account instanceof Response) return account;
          if (pathname === "/v1/responses") return handleChat(request, env, ctx, account);
          if (pathname === "/v1/purchases") return handlePurchase(request, env, account);
          return Response.json({ balance: (await balance(env.DB, account)) / 1e6 });
        }
        default:
          return error(404, "not_found_error", "Not found.");
      }
    } catch (problem) {
      console.error(problem);
      return error(500, "api_error", "Something went wrong on Oscuru's server.");
    }
  },

  async scheduled(_controller: ScheduledController, env: Env): Promise<void> {
    await recordPlayRefunds(env);
  },
};

// Each app transaction is checked once per instance: the app sends the same one with every request.
const known = new Map<string, string>();

/**
 * The caller's Apple ID for this app, from the app transaction it sends, or the error to answer with.
 * A new Apple ID is given its starting credit; one Oscuru already knows is given none.
 */
async function accountOf(request: Request, env: Env): Promise<string | Response> {
  const jws = (request.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  if (!jws) return error(401, "authentication_error", "Sign in to the App Store to use the assistant.");
  let account = known.get(jws);
  if (!account && jws.startsWith(SESSION_PREFIX)) {
    const signedIn = await sessionAccount(env.DB, jws);
    if (!signedIn) return error(401, "authentication_error", "Sign in with Google again to use the assistant.");
    account = signedIn;
    if (known.size >= 1000) known.clear();
    known.set(jws, account);
  }
  if (!account) {
    const app = await verifyAppTransaction(env, jws);
    if (!app?.appTransactionId) return error(401, "authentication_error", "This copy of Oscuru could not be verified with the App Store.");
    account = app.appTransactionId;
    await giveStartingCredit(env.DB, startingCredit(account, env.STARTING_CREDITS, String(app.receiptType ?? "")));
    if (known.size >= 1000) known.clear();
    known.set(jws, account);
  }
  return account;
}

/**
 * POST /v1/purchases: a signed transaction from StoreKit, or from Android a Google Play purchase token.
 * The app finishes (or consumes) the purchase once this answers.
 */
async function handlePurchase(request: Request, env: Env, caller: string): Promise<Response> {
  const body = (await request.json().catch(() => null)) as { transaction?: unknown } | null;
  if (isGoogleAccount(caller)) return handlePlayPurchase(env, caller, typeof body?.transaction === "string" ? body.transaction : "");
  const jws = typeof body?.transaction === "string" ? body.transaction : "";
  const transaction = jws ? await verifyTransaction(env, jws) : null;
  if (!transaction) return error(400, "invalid_request_error", "The purchase is not signed by Apple for Oscuru.");
  const purchase = purchaseFrom(transaction, caller);
  if (typeof purchase === "string") return error(400, "invalid_request_error", `The purchase is ${purchase}.`);
  await record(env.DB, purchase);
  return Response.json({ balance: (await balance(env.DB, caller)) / 1e6 });
}

/**
 * POST /apple/notifications: App Store Server Notifications V2. A purchase counts even if the app
 * never sends it; a refund takes its credit back. Apple signs them, so the endpoint needs no
 * other authentication. Everything else is acknowledged, or Apple keeps retrying.
 */
async function handleNotification(request: Request, env: Env): Promise<Response> {
  const body = (await request.json().catch(() => null)) as { signedPayload?: unknown } | null;
  const payload = typeof body?.signedPayload === "string" ? body.signedPayload : "";
  const notification = payload ? await verifyNotification(env, payload) : null;
  if (!notification) return new Response("Not signed by Apple for Oscuru\n", { status: 400 });
  const signed = notification.data?.signedTransactionInfo;
  const transaction = signed ? await verifyTransaction(env, signed) : null;
  const purchase = transaction ? purchaseFrom(transaction) : null;
  const refundedAt = notification.notificationType === "REFUND" ? (transaction?.revocationDate ?? Date.now()) : null;
  if (purchase && typeof purchase !== "string") {
    if (notification.notificationType === "ONE_TIME_CHARGE") await record(env.DB, purchase);
    if (notification.notificationType === "REFUND" || notification.notificationType === "REFUND_REVERSED") await setRefunded(env.DB, purchase, refundedAt);
  } else if (transaction?.transactionId && (notification.notificationType === "REFUND" || notification.notificationType === "REFUND_REVERSED")) {
    // Apple's record does not say whose it is: the purchase as the app sent it does.
    await setRefundedById(env.DB, transaction.transactionId, refundedAt);
  }
  return new Response(null, { status: 200 });
}

/**
 * POST /v1/google/session: `{ idToken }`, the ID token Sign in with Google gave the app for Oscuru's
 * web client ID. Answers a session token and the account (google:<sub>), and gives a new account its
 * starting credit.
 */
async function handleGoogleSession(request: Request, env: Env): Promise<Response> {
  if (!env.GOOGLE_CLIENT_ID) return error(503, "api_error", "Signing in with Google isn't set up on Oscuru's server yet.");
  const body = (await request.json().catch(() => null)) as { idToken?: unknown } | null;
  const idToken = typeof body?.idToken === "string" ? body.idToken : "";
  const account = idToken ? await googleAccount(env, idToken) : null;
  if (!account) return error(401, "authentication_error", "Google could not confirm who you are. Sign in again.");
  await giveStartingCredit(env.DB, startingCredit(account, env.STARTING_CREDITS, "Google"));
  const token = await startSession(env.DB, account);
  return Response.json({ token, account, balance: (await balance(env.DB, account)) / 1e6 });
}

/** A Google Play purchase, by its token: counted once Play says it is paid for and was bought by the caller. */
async function handlePlayPurchase(env: Env, caller: string, token: string): Promise<Response> {
  if (!token) return error(400, "invalid_request_error", "The purchase has no Google Play purchase token.");
  try {
    const found = await playPurchase(env, token);
    if (!found) return error(400, "invalid_request_error", "Google Play knows no such purchase for Oscuru.");
    const purchase = purchaseFromPlay(found, caller, await obfuscatedAccount(caller));
    if (typeof purchase === "string") return error(400, "invalid_request_error", `The purchase is ${purchase}.`);
    await record(env.DB, purchase);
  } catch (problem) {
    if (problem instanceof PlayUnavailable) return error(503, "api_error", "Google Play purchases aren't set up on Oscuru's server yet.");
    throw problem;
  }
  return Response.json({ balance: (await balance(env.DB, caller)) / 1e6 });
}

/** Every hour: Google Play's refunds and chargebacks of the last two days take their credit back (a refund already recorded stays). */
async function recordPlayRefunds(env: Env): Promise<void> {
  if (!env.PLAY_SERVICE_ACCOUNT || !env.PLAY_PACKAGE) return;
  for (const voided of await voidedPurchases(env, Date.now() - 2 * 86_400_000)) {
    if (!voided.orderId) continue;
    await setRefundedById(env.DB, playTransactionID(voided.orderId), Number(voided.voidedTimeMillis) || Date.now());
  }
}
