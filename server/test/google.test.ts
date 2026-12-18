import { createHash, createPublicKey, generateKeyPairSync, sign, verify } from "node:crypto";
import { describe, expect, it } from "vitest";
import { obfuscatedAccount, type ProductPurchaseV2, purchaseFromPlay, serviceAssertion, verifyIDToken } from "../src/google";
import { TEST_SERVICE_ACCOUNT } from "./google-test-service-account";

const google = generateKeyPairSync("rsa", { modulusLength: 2048 });
const keys = [{ ...google.publicKey.export({ format: "jwk" }), kid: "k1", alg: "RS256", use: "sig" } as JsonWebKey];
const AUDIENCE = "oscuru.apps.googleusercontent.com";
const NOW = 1_800_000_000;

function idToken(claims: Record<string, unknown> = {}, header: Record<string, unknown> = {}, key = google.privateKey): string {
  const part = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const input = `${part({ alg: "RS256", kid: "k1", typ: "JWT", ...header })}.${part({
    iss: "https://accounts.google.com",
    aud: AUDIENCE,
    sub: "108765432109876543210",
    email: "someone@example.com",
    iat: NOW - 10,
    exp: NOW + 3590,
    ...claims,
  })}`;
  return `${input}.${sign("sha256", Buffer.from(input), key).toString("base64url")}`;
}

describe("verifyIDToken", () => {
  it("names the Google account in a token Google signed for Oscuru", async () => {
    expect(await verifyIDToken(idToken(), keys, [AUDIENCE], NOW)).toEqual({ sub: "108765432109876543210", email: "someone@example.com" });
    expect(await verifyIDToken(idToken({ iss: "accounts.google.com" }), keys, [AUDIENCE], NOW)).not.toBeNull();
  });

  it("refuses one signed by anyone else, or with a key Google does not list", async () => {
    expect(await verifyIDToken(idToken({}, {}, generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken(idToken({}, { kid: "k2" }), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken(idToken({}, { alg: "none" }), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken("not.a.token", keys, [AUDIENCE], NOW)).toBeNull();
  });

  it("refuses one for another app, from another issuer, or out of date", async () => {
    expect(await verifyIDToken(idToken({ aud: "other.apps.googleusercontent.com" }), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken(idToken({ iss: "https://evil.example.com" }), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken(idToken({ exp: NOW - 600 }), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken(idToken({ iat: NOW + 600 }), keys, [AUDIENCE], NOW)).toBeNull();
    expect(await verifyIDToken(idToken({ sub: "" }), keys, [AUDIENCE], NOW)).toBeNull();
  });

  it("allows a few minutes of clock difference", async () => {
    expect(await verifyIDToken(idToken({ exp: NOW - 60 }), keys, [AUDIENCE], NOW)).not.toBeNull();
  });
});

describe("obfuscatedAccount", () => {
  it("is the account's SHA-256 in hex, as the app sends it to Play", async () => {
    expect(await obfuscatedAccount("google:1")).toBe(createHash("sha256").update("google:1").digest("hex"));
    expect((await obfuscatedAccount("google:108765432109876543210")).length).toBe(64);
  });
});

describe("purchaseFromPlay", () => {
  const caller = "google:108765432109876543210";
  const record = (fields: Partial<ProductPurchaseV2> = {}): ProductPurchaseV2 => ({
    orderId: "GPA.3301-2290-1234-56789",
    obfuscatedExternalAccountId: createHash("sha256").update(caller).digest("hex"),
    purchaseCompletionTime: "2026-12-18T12:00:00Z",
    purchaseStateContext: { purchaseState: "PURCHASED" },
    productLineItem: [{ productId: "com.rudilosso.oscuru.credits.250", productOfferDetails: { quantity: 1 } }],
    ...fields,
  });
  const obfuscated = createHash("sha256").update(caller).digest("hex");

  it("credits the pack to the caller, keyed by Play's order", () => {
    expect(purchaseFromPlay(record(), caller, obfuscated)).toEqual({
      transactionId: "play-GPA.3301-2290-1234-56789",
      account: caller,
      product: "com.rudilosso.oscuru.credits.250",
      credit: 2_500_000,
      environment: "Play",
      purchasedAt: Date.parse("2026-12-18T12:00:00Z"),
      refundedAt: null,
    });
  });

  it("counts several of a pack, and marks test purchases", () => {
    const many = purchaseFromPlay(
      record({ productLineItem: [{ productId: "com.rudilosso.oscuru.credits.1000", productOfferDetails: { quantity: 2 } }], testPurchaseContext: { fopType: "TEST" } }),
      caller,
      obfuscated,
    );
    expect(many).toMatchObject({ credit: 20_000_000, environment: "Play test" });
  });

  it("refuses what is not paid for, someone else's, or not a pack", () => {
    expect(purchaseFromPlay(record({ purchaseStateContext: { purchaseState: "PENDING" } }), caller, obfuscated)).toBe("still waiting to be paid");
    expect(purchaseFromPlay(record({ purchaseStateContext: { purchaseState: "CANCELLED" } }), caller, obfuscated)).toBe("not paid for");
    expect(purchaseFromPlay(record({ obfuscatedExternalAccountId: undefined }), caller, obfuscated)).toBe("someone else's");
    expect(purchaseFromPlay(record(), "google:2", "0".repeat(64))).toBe("someone else's");
    expect(purchaseFromPlay(record({ productLineItem: [{ productId: "com.other" }] }), caller, obfuscated)).toBe("not one of Oscuru's credit packs");
    expect(purchaseFromPlay(record({ productLineItem: [] }), caller, obfuscated)).toBe("not one of Oscuru's credit packs");
    expect(purchaseFromPlay(record({ orderId: undefined }), caller, obfuscated)).toBe("missing its order");
  });
});

describe("serviceAssertion", () => {
  it("is signed with the service account's key, for Play's scope and Google's token endpoint", async () => {
    const account = JSON.parse(TEST_SERVICE_ACCOUNT);
    const jwt = await serviceAssertion(account, "https://oauth2.googleapis.com/token", "https://www.googleapis.com/auth/androidpublisher", NOW);
    const [header, claims, signature] = jwt.split(".");
    expect(verify("sha256", Buffer.from(`${header}.${claims}`), createPublicKey(account.private_key), Buffer.from(signature, "base64url"))).toBe(true);
    expect(JSON.parse(Buffer.from(claims, "base64url").toString())).toEqual({
      iss: account.client_email,
      scope: "https://www.googleapis.com/auth/androidpublisher",
      aud: "https://oauth2.googleapis.com/token",
      iat: NOW,
      exp: NOW + 3600,
    });
  });
});
