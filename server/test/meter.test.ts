import { describe, expect, it } from "vitest";
import { appendCharge, meter } from "../src/messages";
import { MODELS } from "../src/models";

const sonnet = MODELS[0];

/** A stream that hands out `text` in pieces of `size` characters, as a network would. */
function streamOf(text: string, size = 7, failAfter?: number): ReadableStream<Uint8Array> {
  const bytes = new TextEncoder().encode(text);
  let offset = 0;
  return new ReadableStream({
    pull(controller) {
      if (failAfter !== undefined && offset >= failAfter) return controller.error(new Error("connection reset"));
      if (offset >= bytes.length) return controller.close();
      controller.enqueue(bytes.slice(offset, offset + size));
      offset += size;
    },
  });
}

const event = (type: string, data: object) => `event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`;
const start = event("message_start", {
  message: { id: "msg_1", model: "claude-sonnet-5-5", usage: { input_tokens: 1000, cache_read_input_tokens: 20_000, cache_creation_input_tokens: 0, output_tokens: 1 } },
});
const text = (words: string) => event("content_block_delta", { index: 0, delta: { type: "text_delta", text: words } });
const end = event("message_delta", { delta: { stop_reason: "end_turn" }, usage: { output_tokens: 300 } }) + event("message_stop", {});

describe("meter", () => {
  it("charges the input from the start and the output from the end", async () => {
    const answer = start + event("content_block_start", { index: 0, content_block: { type: "text", text: "" } }) + text("Done.") + end;
    // 1,000×2 + 20,000×0.1 + 300×10
    expect(await meter(streamOf(answer), sonnet)).toBe(2000 + 2000 + 3000);
  });

  it("keeps the start's counts when the end leaves them out or sends something else", async () => {
    const odd = event("message_delta", { delta: { stop_reason: "end_turn" }, usage: { input_tokens: null, output_tokens: 300 } });
    expect(await meter(streamOf(start + odd), sonnet)).toBe(7000);
  });

  it("charges an answer cut off before the end for its input and what was written", async () => {
    const cut = start + text("x".repeat(400));
    // 400 characters is about 100 tokens: 100×10 on top of the input.
    expect(await meter(streamOf(cut), sonnet)).toBe(4000 + 1000);
    expect(await meter(streamOf(cut + "event: content_block_delta\ndata: {\"ty", 5, start.length + 40), sonnet)).toBeGreaterThan(4000);
  });

  it("charges nothing when nothing started", async () => {
    expect(await meter(streamOf(event("error", { error: { type: "overloaded_error", message: "Overloaded" } })), sonnet)).toBe(0);
  });
});

describe("appendCharge", () => {
  it("passes the answer through and adds the charge at the end", async () => {
    const charged = Promise.resolve({ cost: 0.007, balance: 2.493 });
    const out = await new Response(streamOf(start + end).pipeThrough(appendCharge(charged))).text();
    expect(out.startsWith(start + end)).toBe(true);
    expect(out.slice((start + end).length)).toBe('event: charge\ndata: {"type":"charge","cost":0.007,"balance":2.493}\n\n');
  });

  it("adds nothing when charging failed", async () => {
    const out = await new Response(streamOf(start).pipeThrough(appendCharge(Promise.resolve(null)))).text();
    expect(out).toBe(start);
  });
});
