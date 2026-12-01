import type { AppleEnv } from "./apple";

export interface Env extends AppleEnv {
  DB: D1Database;
  /** Models through AI Gateway, and its logs, signed in as Oscuru's Cloudflare account. */
  AI: Ai;
  /** The AI Gateway the requests go through: its logs (with each request's cost), its routes, its provider keys and limits. */
  GATEWAY_ID: string;
  /** The model every request uses: a dynamic route on the gateway ("dynamic/oscuru"), which takes the OpenAI shape for every provider. */
  MODEL: string;
  /** Tokens a request may hold before the app summarizes older messages: the smallest window MODEL can mean. */
  CONTEXT_WINDOW: string;
}

/** An error in one shape, `{ type, error: { type, message } }`, so the app reads every error the same way. */
export const error = (status: number, type: string, message: string) => Response.json({ type: "error", error: { type, message } }, { status });
