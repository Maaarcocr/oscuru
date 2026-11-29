import { describe, expect, it } from "vitest";
import { cost, MODELS, publicModels } from "../src/models";

const sonnet = MODELS.find((model) => model.id === "claude-sonnet-5-5")!;
const opus = MODELS.find((model) => model.id === "claude-opus-5-5")!;

describe("cost", () => {
  it("prices input and output in millionths of a dollar", () => {
    // 1,000 input tokens at $2 per million, 100 output at $10: $0.002 + $0.001.
    expect(cost(sonnet, { input_tokens: 1000, output_tokens: 100 })).toBe(3000);
    expect(cost(opus, { input_tokens: 1000, output_tokens: 100 })).toBe(6000);
  });

  it("prices the prompt cache: reads at their own price, writes for five minutes and for an hour", () => {
    const usage = {
      input_tokens: 10,
      cache_read_input_tokens: 100_000,
      cache_creation_input_tokens: 3000,
      cache_creation: { ephemeral_5m_input_tokens: 1000, ephemeral_1h_input_tokens: 2000 },
      output_tokens: 500,
    };
    // 10×2 + 100,000×0.1 + 1,000×2.5 + 2,000×4 + 500×10
    expect(cost(sonnet, usage)).toBe(20 + 10_000 + 2_500 + 8_000 + 5_000);
  });

  it("takes writes without a breakdown as five-minute writes", () => {
    expect(cost(sonnet, { cache_creation_input_tokens: 1000 })).toBe(2500);
  });

  it("rounds up, and ignores what is not a count", () => {
    expect(cost(sonnet, { cache_read_input_tokens: 1 })).toBe(1);
    expect(cost(sonnet, { input_tokens: -5, output_tokens: Number.NaN })).toBe(0);
  });
});

describe("publicModels", () => {
  it("lists the default first, with what the app needs", () => {
    expect(publicModels()[0]).toEqual({
      id: "claude-sonnet-5-5",
      name: "Claude Sonnet 5.5",
      context_window: 1_000_000,
      max_output: 128_000,
      price: { input: 2, output: 10 },
    });
  });
});
