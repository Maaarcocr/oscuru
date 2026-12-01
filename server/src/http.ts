import type { AppleEnv } from "./apple";

export interface Env extends AppleEnv {
  DB: D1Database;
  /** Cloudflare's API for the account: api.cloudflare.com/client/v4/accounts/<account>. */
  CF_API: string;
  /** A Cloudflare API token that may call models (Workers AI: Read, AI Gateway: Run) and read AI Gateway's logs (AI Gateway: Read). */
  CF_API_TOKEN: string;
  /** The AI Gateway the requests go through: its routes, its provider keys, its logs (with each request's cost). */
  GATEWAY_ID: string;
  /** The model the app is told to use (GET /v1/models): a route on the gateway, which picks the model itself. */
  MODEL: string;
  /** Tokens a request may hold before the app summarizes older messages: the smallest window MODEL can mean. */
  CONTEXT_WINDOW: string;
}

/** An error in one shape, `{ type, error: { type, message } }`, so the app reads every error the same way. */
export const error = (status: number, type: string, message: string) => Response.json({ type: "error", error: { type, message } }, { status });
