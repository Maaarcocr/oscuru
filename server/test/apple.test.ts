import type { JWSTransactionDecodedPayload } from "@apple/app-store-server-library";
import { describe, expect, it } from "vitest";
import { PACKS, purchaseFrom } from "../src/apple";

const bought = (fields: Partial<JWSTransactionDecodedPayload> = {}) =>
  ({
    transactionId: "2000000000000001",
    productId: "com.rudilosso.oscuru.credits.250",
    appTransactionId: "704289572311221012",
    purchaseDate: 1_800_000_000_000,
    quantity: 1,
    environment: "Sandbox",
    ...fields,
  }) as JWSTransactionDecodedPayload;

describe("purchaseFrom", () => {
  it("credits the pack to the Apple ID Apple names", () => {
    expect(purchaseFrom(bought(), "someone-else")).toEqual({
      transactionId: "2000000000000001",
      account: "704289572311221012",
      product: "com.rudilosso.oscuru.credits.250",
      credit: 2_500_000,
      environment: "Sandbox",
      purchasedAt: 1_800_000_000_000,
      refundedAt: null,
    });
  });

  it("counts every pack bought at once", () => {
    expect((purchaseFrom(bought({ productId: "com.rudilosso.oscuru.credits.1000", quantity: 3 })) as { credit: number }).credit).toBe(30_000_000);
  });

  it("falls back to the caller only when Apple leaves the Apple ID out", () => {
    expect((purchaseFrom(bought({ appTransactionId: undefined }), "caller") as { account: string }).account).toBe("caller");
    expect(purchaseFrom(bought({ appTransactionId: undefined }))).toBe("the purchase does not say whose it is");
  });

  it("records a purchase already refunded as refunded", () => {
    expect((purchaseFrom(bought({ revocationDate: 1_800_000_100_000 })) as { refundedAt: number }).refundedAt).toBe(1_800_000_100_000);
  });

  it("refuses anything that is not a credit pack", () => {
    expect(purchaseFrom(bought({ productId: "com.rudilosso.oscuru.other" }))).toBe("not one of Oscuru's credit packs");
    expect(purchaseFrom(bought({ productId: "constructor" }))).toBe("not one of Oscuru's credit packs");
  });

  it("names every pack after its credits, a hundred to the dollar", () => {
    for (const [product, dollars] of PACKS) expect(product).toBe(`com.rudilosso.oscuru.credits.${dollars * 100}`);
  });
});
