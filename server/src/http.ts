import type { AppleEnv } from "./apple";
import type { GoogleEnv } from "./google";

export interface Env extends AppleEnv, GoogleEnv {
  DB: D1Database;
  /** Cloudflare's API for the account: api.cloudflare.com/client/v4/accounts/<account>. */
  CF_API: string;
  /** A Cloudflare API token that may call models (Workers AI: Read, AI Gateway: Run) and read AI Gateway's logs (AI Gateway: Read). */
  CF_API_TOKEN: string;
  /** The AI Gateway the requests go through: its provider keys, its logs (with each request's cost). */
  GATEWAY_ID: string;
  /** The model every request is given (chat.ts): a name AI Gateway knows, by default an alias on the gateway. */
  MODEL: string;
  /** The credits an Apple ID or Google account is given the first time the server sees it (`startingCredit` in store.ts). */
  STARTING_CREDITS: string;
}

/** An error in one shape, `{ type, error: { type, message } }`, so the app reads every error the same way. */
export const error = (status: number, type: string, message: string) => Response.json({ type: "error", error: { type, message } }, { status });
