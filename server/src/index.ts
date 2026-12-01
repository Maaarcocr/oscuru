import { purchaseFrom, verifyAppTransaction, verifyNotification, verifyTransaction } from "./apple";
import { handleChat } from "./chat";
import { type Env, error } from "./http";
import { balance, record, setRefunded, setRefundedById } from "./store";

// Oscuru's server: credits for the assistant, bought in the app, and the assistant's requests to the
// model the server names, passed on to AI Gateway as they come. The app is the source of
// truth for everything else; the server keeps only purchases and what each Apple ID has spent (store.ts).
//
// Who someone is: their Apple ID for this app, proven by the app transaction StoreKit gives the
// app (Apple-signed), sent as the bearer token. No accounts, sign-up or passwords.
//
//   POST /v1/responses       the assistant's requests, charged to the caller's credit (chat.ts)
//   GET  /v1/models, POST /v1/chat/completions   the same for TestFlight build 59, until it is gone
//   GET  /v1/balance         { balance } in US dollars (the app shows a hundred credits to the dollar)
//   POST /v1/purchases       { transaction: <JWS> } from StoreKit: a credit pack, counted once
//   POST /apple/notifications App Store Server Notifications V2: purchases, refunds, reversed refunds

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const { pathname } = new URL(request.url);
    try {
      switch (`${request.method} ${pathname}`) {
        case "GET /":
          return new Response("Oscuru's server.\n");
        case "GET /v1/models":
          return Response.json({ data: [{ id: env.MODEL, context_window: Number(env.CONTEXT_WINDOW) || 200_000 }] });
        case "POST /apple/notifications":
          return handleNotification(request, env);
        case "POST /v1/responses":
        case "POST /v1/chat/completions":
        case "GET /v1/balance":
        case "POST /v1/purchases": {
          const account = await accountOf(request, env);
          if (account instanceof Response) return account;
          if (pathname === "/v1/responses") return handleChat(request, env, ctx, account, "responses");
          if (pathname === "/v1/chat/completions") return handleChat(request, env, ctx, account, "chat/completions");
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
};

// Each app transaction is checked once per instance: the app sends the same one with every request.
const known = new Map<string, string>();

/** The caller's Apple ID for this app, from the app transaction it sends, or the error to answer with. */
async function accountOf(request: Request, env: Env): Promise<string | Response> {
  const jws = (request.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  if (!jws) return error(401, "authentication_error", "Sign in to the App Store to use the assistant.");
  let account = known.get(jws);
  if (!account) {
    const app = await verifyAppTransaction(env, jws);
    if (!app?.appTransactionId) return error(401, "authentication_error", "This copy of Oscuru could not be verified with the App Store.");
    account = app.appTransactionId;
    if (known.size >= 1000) known.clear();
    known.set(jws, account);
  }
  return account;
}

/** POST /v1/purchases: a signed transaction from StoreKit. The app finishes it once this answers. */
async function handlePurchase(request: Request, env: Env, caller: string): Promise<Response> {
  const body = (await request.json().catch(() => null)) as { transaction?: unknown } | null;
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
