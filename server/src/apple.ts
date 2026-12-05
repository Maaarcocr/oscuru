import type {
  AppTransaction,
  JWSTransactionDecodedPayload,
  ResponseBodyV2DecodedPayload,
  SignedDataVerifier,
} from "@apple/app-store-server-library";
import type { Purchase } from "./store";

// Everything Oscuru knows about a person comes signed by Apple: who they are (the app's download
// by their Apple ID, `appTransactionId`, the same on every device and reinstall), and what they
// bought. Signatures are checked with Apple's own library against Apple Root CA G3.

export const BUNDLE_ID = "com.rudilosso.oscuru";
/** The app's Apple ID in App Store Connect; Apple requires it to verify production data. */
export const APP_APPLE_ID = 6838299074;

/**
 * The credit packs, consumables in App Store Connect, and what each gives in US dollars of model
 * use (each request is charged what Cloudflare logs it as costing, `chat.ts`). The app shows US
 * dollars as credits, a hundred to the dollar: the 250 pack is 250 credits.
 */
export const PACKS = new Map<string, number>([
  ["com.rudilosso.oscuru.credits.250", 2.5],
  ["com.rudilosso.oscuru.credits.500", 5],
  ["com.rudilosso.oscuru.credits.1000", 10],
]);

// https://www.apple.com/certificateauthority/AppleRootCA-G3.cer
// SHA-256 63:34:3A:BF:B8:9A:6A:03:EB:B5:7E:9B:3F:5F:A7:BE:7C:4F:5C:75:6F:30:17:B3:A8:C4:88:C3:65:3E:91:79
const APPLE_ROOT_CA_G3 =
  "MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwSQXBwbGUgUm9vdCBDQSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTETMBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcNMTQwNDMwMTgxOTA2WhcNMzkwNDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBSb290IENBIC0gRzMxJjAkBgNVBAsMHUFwcGxlIENlcnRpZmljYXRpb24gQXV0aG9yaXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYDVQQGEwJVUzB2MBAGByqGSM49AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHcFBbZDuWmBSp3ZHtfTjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA/VhYDKX1DyxNB0cTddqXl5dvMVztK517IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySrMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gAMGUCMQCD6cHEFl4aXTQY2e3v9GwOAEZLuN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4at+qIxUCMG1mihDK1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM6BgD56KyKA==";

/** Set only by `cf dev --mode test` (cloudflare.config.ts), for the end-to-end test. */
export interface AppleEnv {
  APPLE_TEST_ROOT_CA?: string;
}

const der = (base64: string) => Buffer.from(base64, "base64");

// Loaded on first use: the library generates random values when it loads, which Workers allow
// only inside a request, not at startup. TestFlight and development builds are signed for the
// sandbox, the App Store's for production; both count (TestFlight purchases are free, and give
// real credit). Data Xcode signs itself is never accepted.
async function verifiers(env: AppleEnv): Promise<SignedDataVerifier[]> {
  const { Environment, SignedDataVerifier } = await import("@apple/app-store-server-library");
  // Online revocation checks call Apple's OCSP servers; signatures and dates are still checked.
  const list = [
    new SignedDataVerifier([der(APPLE_ROOT_CA_G3)], false, Environment.PRODUCTION, BUNDLE_ID, APP_APPLE_ID),
    new SignedDataVerifier([der(APPLE_ROOT_CA_G3)], false, Environment.SANDBOX, BUNDLE_ID),
  ];
  if (env.APPLE_TEST_ROOT_CA) {
    list.push(new SignedDataVerifier([der(env.APPLE_TEST_ROOT_CA)], false, Environment.SANDBOX, BUNDLE_ID));
  }
  return list;
}

async function firstVerified<T>(env: AppleEnv, verify: (verifier: SignedDataVerifier) => Promise<T>): Promise<T | null> {
  for (const verifier of await verifiers(env)) {
    try {
      return await verify(verifier);
    } catch {
      // Try the next environment.
    }
  }
  return null;
}

export const verifyAppTransaction = (env: AppleEnv, jws: string): Promise<AppTransaction | null> =>
  firstVerified(env, (verifier) => verifier.verifyAndDecodeAppTransaction(jws));

export const verifyTransaction = (env: AppleEnv, jws: string): Promise<JWSTransactionDecodedPayload | null> =>
  firstVerified(env, (verifier) => verifier.verifyAndDecodeTransaction(jws));

export const verifyNotification = (env: AppleEnv, signedPayload: string): Promise<ResponseBodyV2DecodedPayload | null> =>
  firstVerified(env, (verifier) => verifier.verifyAndDecodeNotification(signedPayload));

/**
 * The purchase a verified transaction records, or why it records none. It belongs to the Apple ID
 * Apple names in it; `caller` (the Apple ID sending it) stands in only if Apple's record leaves
 * that out.
 */
export function purchaseFrom(transaction: JWSTransactionDecodedPayload, caller?: string): Purchase | string {
  const product = transaction.productId ?? "";
  const credit = PACKS.get(product);
  if (credit === undefined) return "not one of Oscuru's credit packs";
  const account = transaction.appTransactionId ?? caller;
  if (!transaction.transactionId || !account) return "the purchase does not say whose it is";
  return {
    transactionId: transaction.transactionId,
    account,
    product,
    credit: Math.round(credit * 1e6) * Math.max(1, transaction.quantity ?? 1),
    environment: String(transaction.environment ?? ""),
    purchasedAt: transaction.purchaseDate ?? Date.now(),
    refundedAt: transaction.revocationDate ?? null,
  };
}
