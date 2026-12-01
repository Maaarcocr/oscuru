import { describe, expect, it } from "vitest";
import { appendCharge, loggedCost, upstreamError } from "../src/chat";
import type { Env } from "../src/http";

const noWait = async () => {};

/** An AI binding whose gateway answers log lookups with these replies in turn (a number: not written yet), and keeps what it was asked. */
function logs(...replies: (Partial<AiGatewayLog> | number)[]) {
  const asked: string[] = [];
  const gateway = (id: string) => ({
    async getLog(logId: string) {
      asked.push(`${id}/${logId}`);
      const reply = replies.shift() ?? 404;
      if (typeof reply === "number") throw new Error(`Log Not Found: ${logId}`);
      return reply;
    },
  });
  return { env: { GATEWAY_ID: "oscuru", AI: { gateway } } as unknown as Env, asked };
}

describe("loggedCost", () => {
  it("reads the cost Cloudflare logged for the request", async () => {
    const { env, asked } = logs({ id: "log-1", cost: 0.0123, tokens_in: 21_000, tokens_out: 300 });
    expect(await loggedCost(env, "log-1", noWait)).toBe(0.0123);
    expect(asked).toEqual(["oscuru/log-1"]);
  });

  it("asks again until the log is written, waiting longer each time", async () => {
    const waits: number[] = [];
    const { env } = logs(404, { id: "log-2" }, { id: "log-2", cost: 0.004 });
    expect(await loggedCost(env, "log-2", async (ms) => void waits.push(ms))).toBe(0.004);
    expect(waits).toEqual([500, 1000]);
  });

  it("gives up after about half a minute without a cost", async () => {
    const waits: number[] = [];
    const { env, asked } = logs();
    expect(await loggedCost(env, "log-3", async (ms) => void waits.push(ms))).toBeNull();
    expect(asked.length).toBe(12);
    expect(waits.reduce((a, b) => a + b, 0)).toBeLessThanOrEqual(30_000);
  });

  it("does not take a cost that is not one", async () => {
    const { env } = logs({ cost: -1 }, { cost: "0.01" as unknown as number }, { cost: 0.002 });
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

describe("upstreamError", () => {
  const answered = async (status: number, body: unknown) => {
    const response = await upstreamError(new Response(typeof body === "string" ? body : JSON.stringify(body), { status }));
    return { status: response.status, ...((await response.json()) as { error: { type: string; message: string } }).error };
  };

  it("passes on what the model's provider said about the request", async () => {
    expect(await answered(400, { error: { message: "messages: too long" } })).toEqual({ status: 400, type: "api_error", message: "messages: too long" });
    expect(await answered(400, { errors: [{ code: 7003, message: "Model execution failed (User Input Error): bad tool" }] })).toMatchObject({
      message: "Model execution failed (User Input Error): bad tool",
    });
    expect(await answered(500, { internalCode: 2002, name: "AiError", description: "Model execution failed (Error)" })).toMatchObject({
      status: 500,
      message: "Model execution failed (Error)",
    });
  });

  it("does not blame the person for what only Oscuru can fix", async () => {
    for (const [status, body] of [
      [402, { errors: [{ code: 2052, message: "Insufficient unified billing balance for this request. Your available balance is $0.12." }] }],
      [401, { errors: [{ code: 2009, message: "Credential error: your credential is invalid or was rejected by the provider" }] }],
      [403, { errors: [{ code: 2049, message: "Unified billing is not enabled for this gateway." }] }],
    ] as const) {
      const error = await answered(status, body);
      expect(error.status).toBe(503);
      expect(error.message).not.toMatch(/balance|credential|unified/i);
    }
  });

  it("reads a spend limit on the gateway as a limit, and any other 429 as busy", async () => {
    expect(await answered(429, { errors: [{ message: "Spend limit exceeded" }] })).toEqual({
      status: 429,
      type: "rate_limit_error",
      message: "The assistant has reached its limit for now. Try again later.",
    });
    expect((await answered(429, { errors: [{ code: 2018, message: "Unified billing rate limit exceeded for this gateway. Please reduce request rate or use BYOK." }] })).message).toBe(
      "The assistant is busy. Try again in a moment.",
    );
  });
});
