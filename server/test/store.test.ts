import { describe, expect, it } from "vitest";
import { startingCredit } from "../src/store";

describe("startingCredit", () => {
  it("is a purchase of Oscuru's own, one per Apple ID", () => {
    expect(startingCredit("704289572311221012", "100", "Production")).toMatchObject({
      transactionId: "start-704289572311221012",
      account: "704289572311221012",
      product: "start",
      credit: 1_000_000,
      environment: "Production",
      refundedAt: null,
    });
  });

  it("counts credits a hundred to the dollar", () => {
    expect(startingCredit("a", "50", "Sandbox").credit).toBe(500_000);
    expect(startingCredit("a", "250", "Sandbox").credit).toBe(2_500_000);
  });

  it("gives none for anything but a positive number, and still records that it gave none", () => {
    for (const credits of ["0", "", "-100", "lots"]) expect(startingCredit("a", credits, "Production").credit).toBe(0);
  });
});
