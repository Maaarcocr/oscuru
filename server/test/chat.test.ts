import { afterEach, describe, expect, it, vi } from "vitest";
import { appendCharge, loggedCost, settings, upstreamError, withSettings } from "../src/chat";
import type { Env } from "../src/http";

const env = { CF_API: "https://api.example/client/v4/accounts/acct", GATEWAY_ID: "oscuru", CF_API_TOKEN: "token" } as Env;
const noWait = async () => {};

/** Answers the Logs API with these replies in turn (a number: that status), and keeps what it was asked. */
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
    expect(await answered(500, { errors: [{ code: 2002, message: "Model execution failed (Error)" }] })).toMatchObject({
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

describe("withSettings", () => {
  const server = settings({ MODEL: "custom/oscuru" } as Env);
  const post = (body: BodyInit) => new Request("https://api.oscuru.com/v1/responses", { method: "POST", body, duplex: "half" } as RequestInit);

  it("puts the server's settings in front of what the app wrote, and leaves the rest as it came", async () => {
    const app = '{"input":[{"role":"user","content":[{"type":"input_text","text":"Make it warmer. {braces} and \\"quotes\\""}]}],"stream":true}';
    const sent = await new Response(await withSettings(post(streamOf(app)), server)).text();
    expect(sent).toBe('{"model":"custom/oscuru","store":false,"include":["reasoning.encrypted_content"],"prompt_cache_options":{"mode":"implicit"},' + app.slice(1));
    expect(JSON.parse(sent)).toEqual({ ...server, ...JSON.parse(app) });
  });

  it("refuses what is not a JSON object, without reading it", async () => {
    expect(await withSettings(post("[1,2,3]"), server)).toBeNull();
    expect(await withSettings(post(""), server)).toBeNull();
    expect(await withSettings(new Request("https://api.oscuru.com/v1/responses", { method: "POST" }), server)).toBeNull();
  });
});
