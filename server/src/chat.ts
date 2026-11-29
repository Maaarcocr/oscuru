import { balance, charge } from "./store";
import { type Env, error } from "./http";

// POST /v1/chat/completions: the assistant's requests, in the OpenAI Chat Completions shape that
// Cloudflare's unified API takes for every provider's models. The server chooses the model (MODEL: one
// model, or an AI Gateway dynamic route that picks one and its fallbacks), so the app never names one.
// The request goes on once the account has credit, and the answer streams back unchanged.
//
// What a request cost is Cloudflare's own figure: AI Gateway logs every request with its cost, worked
// out from the tokens the answer reports at the prices of the model that answered. The server knows no
// prices. Once the answer has ended it reads the request's log entry and charges that cost; the app
// gets one more line at the very end with the charge and the balance left.
//
// Only messages and the app's own function tools go through, streamed. Nothing else a request could
// ask for (no other tools, no settings that change the price).

const FIELDS = new Set(["model", "messages", "tools", "tool_choice", "parallel_tool_calls", "stream", "stream_options"]);
/** How long the app's answer waits, after it has ended, for the charge to be known. It is made either way. */
const TELL_WITHIN = 5000;

/** What a request cost and the balance left after it, in US dollars. */
export interface Charge {
  cost: number;
  balance: number;
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

export async function handleChat(request: Request, env: Env, ctx: ExecutionContext, account: string): Promise<Response> {
  let body: Record<string, unknown>;
  try {
    body = await request.json();
  } catch {
    return error(400, "invalid_request_error", "The request is not JSON.");
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) return error(400, "invalid_request_error", "The request is not a JSON object.");
  const unsupported = Object.keys(body).find((key) => !FIELDS.has(key));
  if (unsupported) return error(400, "invalid_request_error", `"${unsupported}" is not supported.`);
  if (body.stream !== true) return error(400, "invalid_request_error", "Requests must be streamed.");
  const tools = Array.isArray(body.tools) ? body.tools : [];
  if (tools.some((tool) => !tool || typeof tool !== "object" || (tool as { type?: unknown }).type !== "function")) {
    return error(400, "invalid_request_error", "Only the app's own tools are supported.");
  }
  if ((await balance(env.DB, account)) <= 0) return error(402, "billing_error", "Out of credits.");

  const upstream = await fetch(`${env.CF_API}/ai/v1/chat/completions`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${env.CF_API_TOKEN}`,
      "content-type": "application/json",
      "cf-aig-gateway-id": env.GATEWAY_ID,
      "cf-aig-metadata": JSON.stringify({ account }),
      // The photos stay out of the gateway's logs, which keep the model, tokens and cost.
      "cf-aig-collect-log-payload": "false",
      "cf-aig-skip-cache": "true",
    },
    // The token counts at the end of the stream are what the gateway works the cost out from.
    body: JSON.stringify({ ...body, model: env.MODEL, stream: true, stream_options: { include_usage: true } }),
  });
  if (!upstream.ok || !upstream.body) {
    // The model's (or Cloudflare's) error. Nothing was generated, so nothing is charged.
    return upstreamError(upstream);
  }

  // Two copies of the answer: one for the app, and one read here to the end even if the app goes
  // away meanwhile, so the model finishes and the gateway logs the whole of what it cost.
  const [toApp, toEnd] = upstream.body.tee();
  const logId = upstream.headers.get("cf-aig-log-id") ?? upstream.headers.get("cf-aig-request-id");
  const charged = readToEnd(toEnd)
    .then(() => (logId ? loggedCost(env, logId) : null))
    .then(async (dollars): Promise<Charge | null> => {
      if (dollars === null) {
        console.error("no cost logged; not charged", account, logId);
        return null;
      }
      const amount = Math.ceil(dollars * 1e6);
      return { cost: amount / 1e6, balance: (await charge(env.DB, account, amount)) / 1e6 };
    })
    .catch((problem): null => {
      console.error("charging failed", account, logId, problem);
      return null;
    });
  ctx.waitUntil(charged);
  return new Response(toApp.pipeThrough(appendCharge(Promise.race([charged, sleep(TELL_WITHIN).then(() => null)]))), {
    status: 200,
    headers: { "content-type": "text/event-stream; charset=utf-8", "cache-control": "no-cache" },
  });
}

async function readToEnd(stream: ReadableStream<Uint8Array>): Promise<void> {
  const reader = stream.getReader();
  try {
    while (!(await reader.read()).done);
  } catch {
    // The connection to the gateway broke: what it logged is charged.
  }
}

/**
 * What Cloudflare logged a request as costing, in US dollars (AI Gateway's Logs API). The gateway
 * writes the entry once the answer has ended, so it is asked again, more slowly each time, for
 * about half a minute; null if no cost came.
 */
export async function loggedCost(env: Env, logId: string, wait = sleep): Promise<number | null> {
  const url = `${env.CF_API}/ai-gateway/gateways/${encodeURIComponent(env.GATEWAY_ID)}/logs/${encodeURIComponent(logId)}`;
  for (let attempt = 1; attempt <= 12; attempt++) {
    try {
      const response = await fetch(url, { headers: { authorization: `Bearer ${env.CF_API_TOKEN}` } });
      if (response.ok) {
        const cost = ((await response.json()) as { result?: { cost?: unknown } })?.result?.cost;
        if (typeof cost === "number" && Number.isFinite(cost) && cost >= 0) return cost;
      }
    } catch {
      // Asked again below.
    }
    if (attempt < 12) await wait(Math.min(500 * attempt, 3000));
  }
  return null;
}

/** An error from upstream in the shape the app reads (`error.message`), whichever shape it came in. */
async function upstreamError(upstream: Response): Promise<Response> {
  const text = await upstream.text();
  let json: { error?: { message?: unknown } | string; errors?: { message?: unknown }[] } | null = null;
  try {
    json = JSON.parse(text);
  } catch {
    // Not JSON: its words are the message.
  }
  const message =
    (typeof json?.error === "object" && typeof json.error.message === "string" && json.error.message) ||
    (typeof json?.error === "string" && json.error) ||
    (typeof json?.errors?.[0]?.message === "string" && json.errors[0].message) ||
    text.slice(0, 500) ||
    `The model's provider answered ${upstream.status}`;
  return error(upstream.status, "api_error", message);
}

/** Passes the answer through, and once it has all gone, adds the charge as one last line when it is known. */
export function appendCharge(charged: Promise<Charge | null>): TransformStream<Uint8Array, Uint8Array> {
  return new TransformStream({
    async flush(controller) {
      const result = await charged;
      if (result) controller.enqueue(new TextEncoder().encode(`data: ${JSON.stringify({ type: "charge", ...result })}\n\n`));
    },
  });
}
