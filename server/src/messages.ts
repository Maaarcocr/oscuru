import { cost, MODELS, type Model, type Usage } from "./models";
import { balance, charge } from "./store";
import { type Env, error } from "./http";

// POST /v1/messages: Anthropic's Messages API as the app calls it. The request goes on to AI
// Gateway unchanged, once the account has credit; the answer streams back unchanged, and what it
// cost (from the token counts Anthropic reports in the stream) is charged when it ends. One event
// is added at the very end: what was charged and the balance left.
//
// Only what Oscuru prices goes through: its models, the app's own tools (no server tools, which
// Anthropic bills separately), no fast mode, and of the beta features only those that change
// nothing about the price. Requests must stream.

const ANTHROPIC_VERSION = "2026-10-21";
/** Earlier thinking that no longer matches the conversation is dropped instead of failing the request (the app's `MessagesAPI`). */
const BETAS = new Set(["thinking-binding-controls-2026-08-01"]);
const FIELDS = new Set(["model", "messages", "system", "tools", "tool_choice", "max_tokens", "stream", "thinking", "output_config", "metadata", "stop_sequences", "cache_control"]);

/** What a request cost and the balance left after it, in US dollars. */
export interface Charge {
  cost: number;
  balance: number;
}

export async function handleMessages(request: Request, env: Env, ctx: ExecutionContext, account: string): Promise<Response> {
  const text = await request.text();
  let body: Record<string, unknown>;
  try {
    body = JSON.parse(text);
  } catch {
    return error(400, "invalid_request_error", "The request is not JSON.");
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) return error(400, "invalid_request_error", "The request is not a JSON object.");
  const model = MODELS.find((entry) => entry.id === body.model);
  if (!model) return error(400, "invalid_request_error", `Oscuru offers ${MODELS.map((entry) => entry.id).join(" and ")}.`);
  const unsupported = Object.keys(body).find((key) => !FIELDS.has(key));
  if (unsupported) return error(400, "invalid_request_error", `"${unsupported}" is not supported.`);
  if (body.stream !== true) return error(400, "invalid_request_error", "Requests must be streamed.");
  const tools = Array.isArray(body.tools) ? body.tools : [];
  if (tools.some((tool) => !tool || typeof tool !== "object" || ("type" in tool && tool.type !== "custom"))) {
    return error(400, "invalid_request_error", "Only the app's own tools are supported.");
  }
  if ((await balance(env.DB, account)) <= 0) return error(402, "billing_error", "Out of credits.");

  const betas = (request.headers.get("anthropic-beta") ?? "")
    .split(",")
    .map((name) => name.trim())
    .filter((name) => BETAS.has(name));
  const upstream = await fetch(`${env.GATEWAY_URL.replace(/\/+$/, "")}/v1/messages`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "anthropic-version": request.headers.get("anthropic-version") ?? ANTHROPIC_VERSION,
      ...(betas.length > 0 ? { "anthropic-beta": betas.join(",") } : {}),
      "cf-aig-authorization": `Bearer ${env.AIG_TOKEN}`,
      "cf-aig-metadata": JSON.stringify({ account }),
      // The photos stay out of the gateway's logs, which keep the model, tokens and cost.
      "cf-aig-collect-log-payload": "false",
      "cf-aig-skip-cache": "true",
    },
    body: text,
  });
  if (!upstream.ok || !upstream.body) {
    // Anthropic's (or the gateway's) error, as it came. Nothing was generated, so nothing is charged.
    return new Response(upstream.body, { status: upstream.status, headers: { "content-type": upstream.headers.get("content-type") ?? "application/json" } });
  }

  // Two copies of the answer: one for the app, one read here to the end, even if the app goes away
  // meanwhile, so what was generated is always charged.
  const [toApp, toMeter] = upstream.body.tee();
  const charged = meter(toMeter, model)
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

/** Copies a number field Anthropic reports; anything else is left as it was. */
function merge(usage: Usage, reported: unknown): void {
  if (!reported || typeof reported !== "object") return;
  for (const [key, value] of Object.entries(reported)) {
    if (typeof value === "number") (usage as Record<string, unknown>)[key] = value;
    else if (key === "cache_creation" && value && typeof value === "object") usage.cache_creation = value as Usage["cache_creation"];
  }
}

/**
 * Reads an answer's stream to the end and returns what it cost, in millionths of a dollar. The
 * input's tokens come first (`message_start`), the output's at the end (`message_delta`). An
 * answer cut off before the end is charged its input and the output so far, at about four
 * characters a token.
 */
export async function meter(stream: ReadableStream<Uint8Array>, model: Model): Promise<number> {
  const usage: Usage = {};
  let started = false;
  let finished = false;
  let written = 0;
  const read = (line: string) => {
    if (!line.startsWith("data:")) return;
    let event: { type?: string; message?: { usage?: unknown }; usage?: unknown; delta?: Record<string, unknown> };
    try {
      event = JSON.parse(line.slice(5));
    } catch {
      return;
    }
    if (event.type === "message_start") {
      merge(usage, event.message?.usage);
      started = true;
    } else if (event.type === "message_delta") {
      merge(usage, event.usage);
      finished = true;
    } else if (event.type === "content_block_delta") {
      const delta = event.delta ?? {};
      for (const key of ["text", "thinking", "partial_json"]) if (typeof delta[key] === "string") written += (delta[key] as string).length;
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
      for (const line of lines) read(line.trimEnd());
    }
    read(buffer.trimEnd());
  } catch {
    // The connection to the gateway broke: what came is charged.
  }
  if (!started) return 0;
  if (!finished) usage.output_tokens = Math.max(usage.output_tokens ?? 0, Math.ceil(written / 4));
  return cost(model, usage);
}

/** Passes the answer through, and once it has all gone, adds the charge as one last event. */
export function appendCharge(charged: Promise<Charge | null>): TransformStream<Uint8Array, Uint8Array> {
  return new TransformStream({
    async flush(controller) {
      const result = await charged;
      if (result) controller.enqueue(new TextEncoder().encode(`event: charge\ndata: ${JSON.stringify({ type: "charge", ...result })}\n\n`));
    },
  });
}
