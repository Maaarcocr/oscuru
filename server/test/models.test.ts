import { describe, expect, it } from "vitest";
import { cost, PRICES, priceOf } from "../src/models";

describe("priceOf", () => {
  it("finds the model that answered, however its name is written", () => {
    for (const name of ["openai/gpt-6.2-sol", "gpt-6.2-sol", "gpt-6-2-sol", "OpenAI/GPT-6.2-Sol", "gpt-6.2-sol-2026-11-01"]) {
      expect(priceOf(name)).toEqual({ model: "openai/gpt-6.2-sol", price: PRICES.get("openai/gpt-6.2-sol"), known: true });
    }
    expect(priceOf("anthropic/claude-sonnet-5-5").model).toBe("anthropic/claude-sonnet-5.5");
    expect(priceOf("claude-opus-5-5").model).toBe("anthropic/claude-opus-5.5");
    expect(priceOf("gpt-6-luna").model).toBe("openai/gpt-6-luna");
  });

  it("charges a model it has no price for at the dearest prices", () => {
    const unknown = priceOf("someone/new-model");
    expect(unknown.known).toBe(false);
    expect(unknown.price.output).toBe(Math.max(...[...PRICES.values()].map((price) => price.output)));
  });
});

describe("cost", () => {
  const sol = PRICES.get("openai/gpt-6.2-sol")!;

  it("prices input and output in millionths of a dollar", () => {
    // 1,000 input tokens at $2 per million, 100 output at $10: $0.002 + $0.001.
    expect(cost(sol, { prompt_tokens: 1000, completion_tokens: 100 })).toBe(3000);
  });

  it("prices what the cache held and what was written to it apart from the rest of the prompt", () => {
    const usage = { prompt_tokens: 24_000, completion_tokens: 500, prompt_tokens_details: { cached_tokens: 20_000, cache_write_tokens: 3000 } };
    // 1,000 fresh × 2 + 20,000 read × 0.1 + 3,000 written × 2.5 + 500 × 10
    expect(cost(sol, usage)).toBe(2000 + 2000 + 7500 + 5000);
  });

  it("rounds up, and ignores what is not a count or adds up to more than the prompt", () => {
    expect(cost(sol, { prompt_tokens: 1, prompt_tokens_details: { cached_tokens: 1 } })).toBe(1);
    expect(cost(sol, { prompt_tokens: 10, prompt_tokens_details: { cached_tokens: 50 } })).toBe(1);
    expect(cost(sol, { prompt_tokens: -5, completion_tokens: Number.NaN })).toBe(0);
  });
});
