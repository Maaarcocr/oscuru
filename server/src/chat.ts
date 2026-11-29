import { cost, priceOf, type Usage } from "./models";
import { balance, charge } from "./store";
import { type Env, error } from "./http";

// POST /v1/chat/completions: the assistant's requests, in the OpenAI Chat Completions shape that
// Cloudflare's unified API takes for every provider's models. The server chooses the model (MODEL: one
// model, or an AI Gateway dynamic route that picks one and its fallbacks), so the app never names one.
// The request goes on once the account has credit; the answer streams back unchanged, and what it cost
// (from the token counts in its last chunk, at the prices of the model that answered) is charged when it
// ends. One event is added at the very end: what was charged and the balance left.
//
// Only what can be priced goes through: messages and the app's own function tools, streamed. Nothing
// else a request could ask for (no other tools, no settings that change the price).

const FIELDS = new Set(["model", "messages", "tools", "tool_choice", "parallel_tool_calls", "stream", "stream_options"]);

/** What a request cost and the balance left after it, in US dollars. */
export interface Charge {
  cost: number;
  balance: number;
}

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

  const upstream = await fetch(env.AI_URL, {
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
    body: JSON.stringify({ ...body, model: env.MODEL, stream: true, stream_options: { include_usage: true } }),
  });
  if (!upstream.ok || !upstream.body) {
    // The model's (or Cloudflare's) error. Nothing was generated, so nothing is charged.
    return upstreamError(upstream);
  }

  // Two copies of the answer: one for the app, one read here to the end, even if the app goes away
  // meanwhile, so what was generated is always charged.
  const [toApp, toMeter] = upstream.body.tee();
  const answeredBy = upstream.headers.get("cf-aig-model");
  const charged = meter(toMeter, answeredBy ?? env.MODEL)
    .then(async (amount): Promise<Charge> => ({ cost: amount / 1e6, balance: (await charge(env.DB, account, amount)) / 1e6 }))
    .catch((problem): null => {
      console.error("charging failed", account, problem);
      return null;
    });
  ctx.waitUntil(charged);
  return new Response(toApp.pipeThrough(appendCharge(charged)), {
    status: 200,
    headers: { "content-type": "text/event-stream; charset=utf-8", "cache-control": "no-cache" },
  });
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

/**
 * Reads an answer's stream to the end and returns what it cost, in millionths of a dollar. The
 * token counts come in a last chunk of their own (`include_usage`), with the model that answered
 * (the gateway also says it, for a dynamic route). An answer cut off before its counts is charged
 * what it wrote, at about four characters a token.
 */
export async function meter(stream: ReadableStream<Uint8Array>, model: string): Promise<number> {
  let usage: Usage | undefined;
  let named: string | undefined;
  let written = 0;
  let started = false;
  const read = (line: string) => {
    if (!line.startsWith("data:")) return;
    const data = line.slice(5).trim();
    if (data === "[DONE]") return;
    let chunk: { model?: unknown; usage?: unknown; choices?: { delta?: Record<string, unknown> }[] };
    try {
      chunk = JSON.parse(data);
    } catch {
      return;
    }
    started = true;
    if (typeof chunk.model === "string" && chunk.model) named = chunk.model;
    if (chunk.usage && typeof chunk.usage === "object") usage = chunk.usage as Usage;
    const delta = chunk.choices?.[0]?.delta ?? {};
    for (const key of ["content", "reasoning", "reasoning_content"]) if (typeof delta[key] === "string") written += (delta[key] as string).length;
    for (const call of Array.isArray(delta.tool_calls) ? delta.tool_calls : []) {
      const args = (call as { function?: { arguments?: unknown } })?.function?.arguments;
      if (typeof args === "string") written += args.length;
    }
  };
  const reader = stream.pipeThrough(new TextDecoderStream()).getReader();
  let buffer = "";
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buffer += value;
      const lines = buffer.split("\n");
      buffer = lines.pop() ?? "";
      for (const line of lines) read(line.trim());
    }
    read(buffer.trim());
  } catch {
    // The connection to the gateway broke: what came is charged.
  }
  if (!started) return 0;
  const { price, known, model: priced } = priceOf(model.startsWith("dynamic/") ? (named ?? model) : model);
  if (!known) console.error("no price for", model, named, "charged as", priced);
  return cost(price, usage ?? { completion_tokens: Math.ceil(written / 4) });
}

/** Passes the answer through, and once it has all gone, adds the charge as one last event. */
export function appendCharge(charged: Promise<Charge | null>): TransformStream<Uint8Array, Uint8Array> {
  return new TransformStream({
    async flush(controller) {
      const result = await charged;
      if (result) controller.enqueue(new TextEncoder().encode(`data: ${JSON.stringify({ type: "charge", ...result })}\n\n`));
    },
  });
}
