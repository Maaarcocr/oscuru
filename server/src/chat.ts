import { balance, charge } from "./store";
import { type Env, error } from "./http";

// POST /v1/responses: the assistant's requests, passed on to AI Gateway. The app writes the conversation
// and its tool in OpenAI's Responses format, which the gateway's endpoint takes for every provider's
// models, and names no model. The Worker puts in front what is the server's to decide (`settings`: the
// model, and how the provider caches and keeps the request) without opening the rest: it checks who is
// asking and that they have credit, tags the request with their account, tells the gateway to keep the
// photos out of its logs, and streams the request on and the answer back.
//
// What a request cost is Cloudflare's own figure: AI Gateway logs every request with its cost, worked
// out from the tokens the answer reports at the prices of the model that answered. The server knows no
// prices. Once the answer has ended it reads the request's log entry and charges that cost; the app
// gets one more line at the very end with the charge and the balance left.
//
// POST /v1/chat/completions is the same for TestFlight build 59, which writes Chat Completions requests
// and names the model itself (GET /v1/models): passed on as they come. To go when that build has.

/** How long the app's answer waits, after it has ended, for the charge to be known. It is made either way. */
const TELL_WITHIN = 5000;

/** What a request cost and the balance left after it, in US dollars. */
export interface Charge {
  cost: number;
  balance: number;
}

/** The request format the app wrote: OpenAI's Responses format, or (build 59) Chat Completions. */
export type Format = "responses" | "chat/completions";

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/**
 * What the server decides for every request, whatever the app wrote: none of it needs an app release
 * to change.
 * - The model: a name AI Gateway knows. An alias on the gateway (`custom/oscuru`), so which model, or
 *   which set of models and how one is picked, is changed in Cloudflare's dashboard.
 * - Nothing is kept on the provider's side (`store`), so the model's reasoning comes back sealed
 *   (`include`) and the app sends it again with the next step.
 * - The provider caches what a request starts with, so each step reads the steps before it at a
 *   fraction of the price.
 */
export const settings = (env: Env) => ({
  model: env.MODEL,
  store: false,
  include: ["reasoning.encrypted_content"],
  prompt_cache_options: { mode: "implicit" },
});

/**
 * The app's request with the server's settings put in front: `{"input":…}` goes on as
 * `{"model":…,…,"input":…}`. Only its first byte is looked at; the rest, pictures and all, streams
 * through as it comes. Null if what came is not a JSON object.
 */
export async function withSettings(request: Request, settings: object): Promise<ReadableStream<Uint8Array> | null> {
  if (!request.body) return null;
  const reader = request.body.getReader();
  let first = await reader.read();
  while (!first.done && first.value.length === 0) first = await reader.read();
  if (first.done || first.value[0] !== 0x7b) {
    await reader.cancel();
    return null;
  }
  const front = new TextEncoder().encode(`${JSON.stringify(settings).slice(0, -1)},`);
  const rest = first.value.subarray(1);
  // A request that came with its length goes on with one, as a request not touched would.
  const length = Number(request.headers.get("content-length"));
  const { readable, writable } =
    typeof FixedLengthStream === "function" && Number.isInteger(length) && length > 0
      ? new FixedLengthStream(length - 1 + front.length)
      : new TransformStream<Uint8Array, Uint8Array>();
  const writer = writable.getWriter();
  (async () => {
    await writer.write(front);
    await writer.write(rest);
    for (let next = await reader.read(); !next.done; next = await reader.read()) await writer.write(next.value);
    await writer.close();
  })().catch((problem) => writer.abort(problem).catch(() => {}));
  return readable;
}

export async function handleChat(request: Request, env: Env, ctx: ExecutionContext, account: string, format: Format): Promise<Response> {
  if ((await balance(env.DB, account)) <= 0) return error(402, "billing_error", "Out of credits.");
  const body = format === "responses" ? await withSettings(request, settings(env)) : request.body;
  if (!body) return error(400, "invalid_request_error", "The request is not a JSON object.");

  const upstream = await fetch(`${env.CF_API}/ai/v1/${format}`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${env.CF_API_TOKEN}`,
      "content-type": "application/json",
      "cf-aig-gateway-id": env.GATEWAY_ID,
      "cf-aig-metadata": JSON.stringify({ account }),
      // The photos stay out of the gateway's logs, which keep the model, tokens and cost.
      "cf-aig-collect-log-payload": "false",
    },
    body,
  });
  // Nothing was generated, so nothing is charged.
  if (!upstream.ok || !upstream.body) return upstreamError(upstream);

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
  // A streamed answer ends with one more event, the charge; an answer that came whole is left whole.
  const contentType = upstream.headers.get("content-type") ?? "application/json";
  const answer = contentType.includes("text/event-stream")
    ? toApp.pipeThrough(appendCharge(Promise.race([charged, sleep(TELL_WITHIN).then(() => null)])))
    : toApp;
  return new Response(answer, { status: 200, headers: { "content-type": contentType, "cache-control": "no-cache" } });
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

/**
 * The error to answer with when the gateway or the model's provider says no, in the shape the app
 * reads (`error.message`). What only Oscuru can fix (the server's token, a provider key, Cloudflare's
 * credit, access to the model) is not the person's doing, so the app hears only that the assistant
 * is unavailable; the details go to the Worker's logs. A limit (the gateway's request rate, a
 * provider's) reads as one.
 */
export async function upstreamError(upstream: Response): Promise<Response> {
  const text = await upstream.text();
  const message = messageOf(text) || `The model's provider answered ${upstream.status}`;
  if (upstream.status === 401 || upstream.status === 402 || upstream.status === 403) {
    console.error("the gateway refused Oscuru's request", upstream.status, message);
    return error(503, "api_error", "The assistant is not available right now. Try again later.");
  }
  if (upstream.status === 429) {
    const spent = /spend|budget/i.test(text);
    return error(429, "rate_limit_error", spent ? "The assistant has reached its limit for now. Try again later." : "The assistant is busy. Try again in a moment.");
  }
  return error(upstream.status, "api_error", message);
}

/** An error's words, whichever shape it came in: the provider's, or Cloudflare's API's. */
function messageOf(text: string): string {
  let json: { error?: { message?: unknown } | string; errors?: { message?: unknown }[] } | null = null;
  try {
    json = JSON.parse(text);
  } catch {
    // Not JSON: its words are the message.
  }
  return (
    (typeof json?.error === "object" && typeof json.error?.message === "string" && json.error.message) ||
    (typeof json?.error === "string" && json.error) ||
    (typeof json?.errors?.[0]?.message === "string" && json.errors[0].message) ||
    text.slice(0, 500)
  );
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
