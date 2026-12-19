import { PACKS } from "./apple";
import type { Purchase } from "./store";

// Android: who someone is, and what they bought, comes from Google. They sign in with Google once
// (Credential Manager's "Sign in with Google" in the app); the server checks the ID token Google signed
// and gives the app a session token of its own, which it sends from then on (store.ts keeps the
// sessions). Their account is `google:<sub>`, Google's ID for the person: the same on every phone, so
// credits follow them to a new one. Credit packs are bought through Google Play, and the server asks
// Google Play about each before counting it; refunds are read from Play's voided purchases every hour.
// Google accounts and Apple IDs are separate accounts with separate credits.

export interface GoogleEnv {
  /** The OAuth client ID of type Web application the app asks Google for ID tokens for (their audience). Empty: Google sign-in is off. */
  GOOGLE_CLIENT_ID?: string;
  /** The app's package name on Google Play. */
  PLAY_PACKAGE?: string;
  /** The JSON key of the Google Cloud service account Play Console lets view orders (`npx cf workers secrets update`). Unset: Play purchases are refused. */
  PLAY_SERVICE_ACCOUNT?: string;
  /** Only `cf dev --mode test`: a fake of Google's endpoints (certificates, OAuth token, Play Developer API), for the end-to-end test. */
  GOOGLE_TEST_API?: string;
}

const ISSUERS = new Set(["accounts.google.com", "https://accounts.google.com"]);
/** How far a token's times may be off the server's clock. */
const SKEW = 300;

const endpoints = (env: GoogleEnv) => {
  const test = env.GOOGLE_TEST_API;
  return {
    certs: test ? `${test}/oauth2/v3/certs` : "https://www.googleapis.com/oauth2/v3/certs",
    token: test ? `${test}/token` : "https://oauth2.googleapis.com/token",
    play: test ? `${test}/androidpublisher/v3` : "https://androidpublisher.googleapis.com/androidpublisher/v3",
  };
};

// MARK: Base64url and JWTs

const encoder = new TextEncoder();

export function base64url(bytes: Uint8Array | string): string {
  const data = typeof bytes === "string" ? encoder.encode(bytes) : bytes;
  let text = "";
  for (const byte of data) text += String.fromCharCode(byte);
  return btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromBase64url(text: string): Uint8Array {
  const plain = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((text.length + 3) % 4));
  return Uint8Array.from(plain, (char) => char.charCodeAt(0));
}

interface JWTParts {
  header: { alg?: string; kid?: string; typ?: string };
  payload: Record<string, unknown>;
  signed: Uint8Array;
  signature: Uint8Array;
}

function parts(jwt: string): JWTParts | null {
  const pieces = jwt.split(".");
  if (pieces.length !== 3) return null;
  try {
    const decode = (piece: string) => JSON.parse(new TextDecoder().decode(fromBase64url(piece)));
    return { header: decode(pieces[0]), payload: decode(pieces[1]), signed: encoder.encode(`${pieces[0]}.${pieces[1]}`), signature: fromBase64url(pieces[2]) };
  } catch {
    return null;
  }
}

const RS256 = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" } as const;

/** A Google ID token's claims, once its signature, issuer, audience and times are checked. */
export interface GoogleID {
  sub: string;
  email?: string;
}

/**
 * Checks an ID token Google signed (RS256, by one of `keys`, Google's current certificates) for one of
 * `audiences`, and returns who it names; null if anything is off.
 */
export async function verifyIDToken(jwt: string, keys: JsonWebKey[], audiences: string[], now = Date.now() / 1000): Promise<GoogleID | null> {
  const token = parts(jwt);
  if (!token || token.header.alg !== "RS256") return null;
  const jwk = keys.find((key) => (key as { kid?: string }).kid === token.header.kid);
  if (!jwk) return null;
  const key = await crypto.subtle.importKey("jwk", { ...jwk, alg: "RS256", ext: true }, RS256, false, ["verify"]);
  if (!(await crypto.subtle.verify(RS256, key, token.signature, token.signed))) return null;
  const { iss, aud, sub, exp, iat, email } = token.payload;
  if (typeof iss !== "string" || !ISSUERS.has(iss)) return null;
  if (typeof aud !== "string" || !audiences.includes(aud)) return null;
  if (typeof sub !== "string" || !sub) return null;
  if (typeof exp !== "number" || exp + SKEW < now) return null;
  if (typeof iat === "number" && iat - SKEW > now) return null;
  return { sub, email: typeof email === "string" ? email : undefined };
}

// Google's certificates change every few days; each instance keeps them for as long as Google says.
let certificates: { keys: JsonWebKey[]; until: number; fetched: number } | null = null;

async function googleKeys(env: GoogleEnv, kid: string): Promise<JsonWebKey[]> {
  // A key not seen yet means Google has started signing with a new one: fetched again, at most once a minute.
  const listed = certificates?.keys.some((key) => (key as { kid?: string }).kid === kid);
  if (certificates && certificates.until > Date.now() && (listed || certificates.fetched > Date.now() - 60_000)) return certificates.keys;
  const response = await fetch(endpoints(env).certs);
  if (!response.ok) throw new Error(`Google's certificates: ${response.status}`);
  const { keys } = (await response.json()) as { keys: JsonWebKey[] };
  const maxAge = Number(/max-age=(\d+)/.exec(response.headers.get("cache-control") ?? "")?.[1] ?? 3600);
  certificates = { keys, until: Date.now() + maxAge * 1000, fetched: Date.now() };
  return keys;
}

/** The account a Google ID token from the app names: `google:<sub>`, or null if Google did not sign it for Oscuru. */
export async function googleAccount(env: GoogleEnv, idToken: string): Promise<string | null> {
  const audiences = (env.GOOGLE_CLIENT_ID ?? "").split(",").map((id) => id.trim()).filter(Boolean);
  if (audiences.length === 0) return null;
  const kid = parts(idToken)?.header.kid ?? "";
  const known = await verifyIDToken(idToken, await googleKeys(env, kid), audiences);
  return known ? `google:${known.sub}` : null;
}

export const isGoogleAccount = (account: string) => account.startsWith("google:");

/**
 * What the app names the buyer as when it starts a Play purchase (`setObfuscatedAccountId`): a one-way
 * hash of the account, as Google asks, so Play's records name no one. Hex SHA-256: 64 characters, Play's limit.
 */
export async function obfuscatedAccount(account: string): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(account)));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

// MARK: Google Play

interface ServiceAccount {
  client_email: string;
  private_key: string;
  token_uri?: string;
}

function pemToDER(pem: string): Uint8Array {
  const body = pem.replace(/-----(BEGIN|END) [A-Z ]+-----/g, "").replace(/\s+/g, "");
  return Uint8Array.from(atob(body), (char) => char.charCodeAt(0));
}

/** The signed assertion a service account trades for an access token (OAuth 2.0 JWT bearer grant). */
export async function serviceAssertion(account: ServiceAccount, audience: string, scope: string, now = Math.floor(Date.now() / 1000)): Promise<string> {
  const key = await crypto.subtle.importKey("pkcs8", pemToDER(account.private_key), RS256, false, ["sign"]);
  const header = base64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = base64url(JSON.stringify({ iss: account.client_email, scope, aud: audience, iat: now, exp: now + 3600 }));
  const signature = new Uint8Array(await crypto.subtle.sign(RS256, key, encoder.encode(`${header}.${claims}`)));
  return `${header}.${claims}.${base64url(signature)}`;
}

let access: { token: string; until: number } | null = null;

async function playToken(env: GoogleEnv): Promise<string> {
  if (access && access.until > Date.now()) return access.token;
  if (!env.PLAY_SERVICE_ACCOUNT) throw new PlayUnavailable();
  const account = JSON.parse(env.PLAY_SERVICE_ACCOUNT) as ServiceAccount;
  const audience = endpoints(env).token;
  const assertion = await serviceAssertion(account, audience, "https://www.googleapis.com/auth/androidpublisher");
  const response = await fetch(audience, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }),
  });
  if (!response.ok) throw new Error(`Google's OAuth token: ${response.status} ${await response.text()}`);
  const { access_token, expires_in } = (await response.json()) as { access_token: string; expires_in?: number };
  access = { token: access_token, until: Date.now() + ((expires_in ?? 3600) - 120) * 1000 };
  return access_token;
}

/** Google Play purchases can't be checked: the server has no service account for Play yet. */
export class PlayUnavailable extends Error {}

async function play(env: GoogleEnv, path: string): Promise<Response> {
  const response = await fetch(`${endpoints(env).play}/applications/${env.PLAY_PACKAGE}${path}`, {
    headers: { authorization: `Bearer ${await playToken(env)}` },
  });
  if (response.status === 401) access = null;
  return response;
}

/** Play's record of a one-time purchase (Play Developer API, `purchases.productsv2`). Only the fields read here. */
export interface ProductPurchaseV2 {
  orderId?: string;
  obfuscatedExternalAccountId?: string;
  purchaseCompletionTime?: string;
  purchaseStateContext?: { purchaseState?: "PURCHASE_STATE_UNSPECIFIED" | "PURCHASED" | "CANCELLED" | "PENDING" };
  testPurchaseContext?: { fopType?: string };
  productLineItem?: { productId?: string; productOfferDetails?: { quantity?: number; refundableQuantity?: number } }[];
}

/** Play's record of a purchase, by the purchase token the app was given; null if Play knows no such purchase. */
export async function playPurchase(env: GoogleEnv, token: string): Promise<ProductPurchaseV2 | null> {
  const response = await play(env, `/purchases/productsv2/tokens/${encodeURIComponent(token)}`);
  if (response.status === 400 || response.status === 404 || response.status === 410) return null;
  if (!response.ok) throw new Error(`Google Play: ${response.status} ${await response.text()}`);
  return (await response.json()) as ProductPurchaseV2;
}

/** The key a Play purchase is kept under: Play's order ID, which every paid or test purchase has. */
export const playTransactionID = (orderId: string) => `play-${orderId}`;

/**
 * The purchase a Play record gives `caller`, or why it gives none. The record must be for one of
 * Oscuru's packs, paid for, and bought by the caller (the app names the buyer as `obfuscated`).
 * Test purchases (Play's license testers) count, like TestFlight's.
 */
export function purchaseFromPlay(record: ProductPurchaseV2, caller: string, obfuscated: string): Purchase | string {
  const state = record.purchaseStateContext?.purchaseState;
  if (state === "PENDING") return "still waiting to be paid";
  if (state !== "PURCHASED") return "not paid for";
  if (record.obfuscatedExternalAccountId !== obfuscated) return "someone else's";
  if (!record.orderId) return "missing its order";
  let credit = 0;
  let product = "";
  for (const item of record.productLineItem ?? []) {
    const pack = PACKS.get(item.productId ?? "");
    if (pack === undefined) return "not one of Oscuru's credit packs";
    product ||= item.productId ?? "";
    credit += Math.round(pack * 1e6) * Math.max(1, item.productOfferDetails?.quantity ?? 1);
  }
  if (!product) return "not one of Oscuru's credit packs";
  const completed = Date.parse(record.purchaseCompletionTime ?? "");
  return {
    transactionId: playTransactionID(record.orderId),
    account: caller,
    product,
    credit,
    environment: record.testPurchaseContext ? "Play test" : "Play",
    purchasedAt: Number.isFinite(completed) ? completed : Date.now(),
    refundedAt: null,
  };
}

/** A purchase Play refunded or charged back, from its voided purchases list. */
export interface VoidedPurchase {
  orderId?: string;
  voidedTimeMillis?: string;
}

/**
 * Play's one-time purchases voided (refunded, charged back, cancelled) since `since`, all pages of them.
 * Play keeps them for 30 days, so asking every hour for the last two days misses none.
 */
export async function voidedPurchases(env: GoogleEnv, since: number): Promise<VoidedPurchase[]> {
  const all: VoidedPurchase[] = [];
  let page = "";
  do {
    const query = new URLSearchParams({ startTime: String(since), type: "0", maxResults: "1000" });
    if (page) query.set("token", page);
    const response = await play(env, `/purchases/voidedpurchases?${query}`);
    if (!response.ok) throw new Error(`Google Play voided purchases: ${response.status} ${await response.text()}`);
    const body = (await response.json()) as { voidedPurchases?: VoidedPurchase[]; tokenPagination?: { nextPageToken?: string } };
    all.push(...(body.voidedPurchases ?? []));
    page = body.tokenPagination?.nextPageToken ?? "";
  } while (page);
  return all;
}
