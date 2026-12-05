// Signs fake App Store data with the test-only chain in test/apple-test-ca, in Apple's JWS format.
// The server accepts it only under `cf dev --mode test`.
import { createPrivateKey, randomUUID, sign } from "node:crypto";
import { readFileSync } from "node:fs";

const dir = new URL("./apple-test-ca/", import.meta.url);
const pemToDer = (name) => readFileSync(new URL(name, dir), "utf8").replace(/-----[^-]+-----|\s/g, "");
const chain = [pemToDer("leaf.pem"), pemToDer("intermediate.pem"), pemToDer("root.pem")];
const key = createPrivateKey(readFileSync(new URL("leaf.pkcs8.pem", dir)));
const b64url = (value) => Buffer.from(typeof value === "string" ? value : JSON.stringify(value)).toString("base64url");
const BUNDLE_ID = "com.rudilosso.oscuru";

export function signJWS(payload, signingKey = key) {
  const input = `${b64url({ alg: "ES256", x5c: chain })}.${b64url(payload)}`;
  const signature = sign("sha256", Buffer.from(input), { key: signingKey, dsaEncoding: "ieee-p1363" });
  return `${input}.${signature.toString("base64url")}`;
}

/** The app's download by one Apple ID, as StoreKit's AppTransaction carries it; override any field. */
export function appTransaction(appTransactionId, fields = {}) {
  const now = Date.now();
  return signJWS({
    receiptType: "Sandbox",
    bundleId: BUNDLE_ID,
    applicationVersion: "1",
    originalApplicationVersion: "1",
    receiptCreationDate: now,
    requestDate: now,
    originalPurchaseDate: now - 86_400_000,
    deviceVerification: Buffer.from(randomUUID()).toString("base64"),
    deviceVerificationNonce: randomUUID(),
    appTransactionId,
    originalPlatform: "iOS",
    ...fields,
  });
}

/** A signed credit pack purchase; override any field. */
export function purchase(appTransactionId, fields = {}) {
  const now = Date.now();
  return signJWS({
    transactionId: String(2_000_000_000_000_000 + Math.floor(Math.random() * 1e9)),
    originalTransactionId: String(2_000_000_000_000_000 + Math.floor(Math.random() * 1e9)),
    bundleId: BUNDLE_ID,
    productId: "com.rudilosso.oscuru.credits.250",
    purchaseDate: now - 1000,
    originalPurchaseDate: now - 1000,
    quantity: 1,
    type: "Consumable",
    inAppOwnershipType: "PURCHASED",
    signedDate: now,
    environment: "Sandbox",
    appTransactionId,
    ...fields,
  });
}

/** A signed App Store Server Notification V2 carrying `signedTransactionInfo`. */
export function notification(notificationType, signedTransactionInfo) {
  return signJWS({
    notificationType,
    notificationUUID: randomUUID(),
    version: "2.0",
    signedDate: Date.now(),
    data: { bundleId: BUNDLE_ID, environment: "Sandbox", signedTransactionInfo },
  });
}

/** The fields of a JWS, unverified: for reading back what a test signed. */
export const payloadOf = (jws) => JSON.parse(Buffer.from(jws.split(".")[1], "base64url").toString());
