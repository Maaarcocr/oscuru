import { describe, expect, it } from "vitest";
import { appendCharge, meter } from "../src/chat";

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

const chunk = (data: object) => `data: ${JSON.stringify({ id: "chatcmpl-1", object: "chat.completion.chunk", model: "gpt-6.2-sol", ...data })}\n\n`;
const words = (text: string) => chunk({ choices: [{ index: 0, delta: { content: text } }] });
const done = (usage: object) => chunk({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }) + chunk({ choices: [], usage }) + "data: [DONE]\n\n";
const usage = { prompt_tokens: 21_000, completion_tokens: 300, prompt_tokens_details: { cached_tokens: 20_000 } };

describe("meter", () => {
  it("charges the counts in the last chunk at the prices of the model that answered", async () => {
    // 1,000 fresh × 2 + 20,000 cached × 0.1 + 300 × 10, in millionths of a dollar.
    expect(await meter(streamOf(words("Warmer.") + done(usage)), "openai/gpt-6.2-sol")).toBe(7000);
  });

  it("asks a dynamic route's answer which model it was", async () => {
    const luna = streamOf(chunk({ model: "gpt-6-luna", choices: [{ index: 0, delta: { content: "Hi" } }] }) + done(usage).replace(/gpt-6\.2-sol/g, "gpt-6-luna"));
    // 1,000 × 0.1 + 20,000 × 0.01 + 300 × 0.5
    expect(await meter(luna, "dynamic/oscuru")).toBe(100 + 200 + 150);
  });

  it("charges an answer cut off before its counts for what it wrote", async () => {
    const script = chunk({ choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: "x".repeat(200) } }] } }] });
    // 400 characters is about 100 tokens, at $10 per million.
    expect(await meter(streamOf(words("y".repeat(200)) + script), "openai/gpt-6.2-sol")).toBe(1000);
    // The connection breaks partway through the script: what came before it is charged.
    const first = words("y".repeat(200));
    expect(await meter(streamOf(first + script, 5, first.length + 10), "openai/gpt-6.2-sol")).toBe(500);
  });

  it("charges nothing when nothing came", async () => {
    expect(await meter(streamOf("data: [DONE]\n\n"), "openai/gpt-6.2-sol")).toBe(0);
  });
});

describe("appendCharge", () => {
  it("passes the answer through and adds the charge at the end", async () => {
    const answer = words("Done.") + done(usage);
    const out = await new Response(streamOf(answer).pipeThrough(appendCharge(Promise.resolve({ cost: 0.007, balance: 2.493 })))).text();
    expect(out.startsWith(answer)).toBe(true);
    expect(out.slice(answer.length)).toBe('data: {"type":"charge","cost":0.007,"balance":2.493}\n\n');
  });

  it("adds nothing when charging failed", async () => {
    const answer = words("Done.");
    expect(await new Response(streamOf(answer).pipeThrough(appendCharge(Promise.resolve(null)))).text()).toBe(answer);
  });
});
