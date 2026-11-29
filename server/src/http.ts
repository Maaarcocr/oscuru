import type { AppleEnv } from "./apple";

export interface Env extends AppleEnv {
  DB: D1Database;
  /** Cloudflare's unified chat completions API (api.cloudflare.com/client/v4/accounts/…/ai/v1/chat/completions). */
  AI_URL: string;
  /** The AI Gateway the requests go through: its logs, its dynamic routes, its stored provider keys. */
  GATEWAY_ID: string;
  /** The model every request uses: a model ("openai/gpt-6.2-sol") or a dynamic route ("dynamic/oscuru"). */
  MODEL: string;
  /** Tokens a request may hold before the app summarizes older messages: the smallest window MODEL can mean. */
  CONTEXT_WINDOW: string;
  /** A Cloudflare API token that may use Workers AI and AI Gateway. */
  CF_API_TOKEN: string;
}

/** An error in one shape, `{ type, error: { type, message } }`, so the app reads every error the same way. */
export const error = (status: number, type: string, message: string) => Response.json({ type: "error", error: { type, message } }, { status });
