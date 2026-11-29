import { afterEach, describe, expect, it, vi } from "vitest";
import { appendCharge, loggedCost } from "../src/chat";
import type { Env } from "../src/http";

const env = { CF_API: "https://api.example/client/v4/accounts/acct", GATEWAY_ID: "oscuru", CF_API_TOKEN: "token" } as Env;
const noWait = async () => {};

/** Answers the Logs API with these replies in turn, and keeps what it was asked. */
function logs(...replies: (object | number)[]) {
  const asked: { url: string; auth: string | null }[] = [];
  vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
    asked.push({ url, auth: new Headers(init.headers).get("authorization") });
    const reply = replies.shift() ?? 404;
    return typeof reply === "number" ? new Response("{}", { status: reply }) : Response.json(reply);
  });
  return asked;
}

afterEach(() => vi.unstubAllGlobals());

describe("loggedCost", () => {
  it("reads the cost Cloudflare logged for the request", async () => {
    const asked = logs({ success: true, result: { id: "log-1", cost: 0.0123, tokens_in: 21_000, tokens_out: 300 } });
    expect(await loggedCost(env, "log-1", noWait)).toBe(0.0123);
    expect(asked).toEqual([{ url: "https://api.example/client/v4/accounts/acct/ai-gateway/gateways/oscuru/logs/log-1", auth: "Bearer token" }]);
  });

  it("asks again until the log is written, waiting longer each time", async () => {
    const waits: number[] = [];
    logs(404, { success: true, result: { id: "log-2" } }, { success: true, result: { id: "log-2", cost: 0.004 } });
    expect(await loggedCost(env, "log-2", async (ms) => void waits.push(ms))).toBe(0.004);
    expect(waits).toEqual([500, 1000]);
  });

  it("gives up after about half a minute without a cost", async () => {
    const waits: number[] = [];
    const asked = logs();
    expect(await loggedCost(env, "log-3", async (ms) => void waits.push(ms))).toBeNull();
    expect(asked.length).toBe(12);
    expect(waits.reduce((a, b) => a + b, 0)).toBeLessThanOrEqual(30_000);
  });

  it("does not take a cost that is not one", async () => {
    logs({ result: { cost: -1 } }, { result: { cost: "0.01" } }, { result: { cost: 0.002 } });
    expect(await loggedCost(env, "log-4", noWait)).toBe(0.002);
  });
});

/** A stream that hands out `text` in pieces, as a network would. */
function streamOf(text: string): ReadableStream<Uint8Array> {
  const bytes = new TextEncoder().encode(text);
  let offset = 0;
  return new ReadableStream({
    pull(controller) {
      if (offset >= bytes.length) return controller.close();
      controller.enqueue(bytes.slice(offset, offset + 7));
      offset += 7;
    },
  });
}

describe("appendCharge", () => {
  const answer = 'data: {"choices":[{"index":0,"delta":{"content":"Done."}}]}\n\ndata: [DONE]\n\n';

  it("passes the answer through and adds the charge at the end", async () => {
    const out = await new Response(streamOf(answer).pipeThrough(appendCharge(Promise.resolve({ cost: 0.007, balance: 2.493 })))).text();
    expect(out).toBe(answer + 'data: {"type":"charge","cost":0.007,"balance":2.493}\n\n');
  });

  it("adds nothing when the charge is not known in time", async () => {
    expect(await new Response(streamOf(answer).pipeThrough(appendCharge(Promise.resolve(null)))).text()).toBe(answer);
  });
});
