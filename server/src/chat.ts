import { balance, charge } from "./store";
import { type Env, error } from "./http";

// POST /v1/chat/completions: the assistant's requests, passed on to AI Gateway as they come. The app
// writes the whole request in the OpenAI Chat Completions shape: as the model, the route the server
// names (GET /v1/models), which picks the model and its fallbacks in the gateway; the token counts
// the gateway prices the answer from; prompt caching. The Worker does not open it. It checks who is
// asking and that they have credit, tags the request with their account, tells the gateway to keep
// the photos out of its logs, and streams the request on and the answer back.
//
// What a request cost is Cloudflare's own figure: AI Gateway logs every request with its cost, worked
// out from the tokens the answer reports at the prices of the model that answered. The server knows no
// prices. Once the answer has ended it reads the request's log entry and charges that cost; the app
// gets one more line at the very end with the charge and the balance left.

/** How long the app's answer waits, after it has ended, for the charge to be known. It is made either way. */
const TELL_WITHIN = 5000;

/** What a request cost and the balance left after it, in US dollars. */
export interface Charge {
  cost: number;
  balance: number;
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

export async function handleChat(request: Request, env: Env, ctx: ExecutionContext, account: string): Promise<Response> {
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
    },
    body: request.body,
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
  const body = contentType.includes("text/event-stream")
    ? toApp.pipeThrough(appendCharge(Promise.race([charged, sleep(TELL_WITHIN).then(() => null)])))
    : toApp;
  return new Response(body, { status: 200, headers: { "content-type": contentType, "cache-control": "no-cache" } });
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
