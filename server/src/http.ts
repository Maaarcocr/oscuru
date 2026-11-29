import type { AppleEnv } from "./apple";

export interface Env extends AppleEnv {
  DB: D1Database;
  /** AI Gateway's Anthropic endpoint, without /v1/messages. */
  GATEWAY_URL: string;
  /** Lets the Worker use the gateway (an authenticated gateway); the gateway holds the Anthropic key. */
  AIG_TOKEN: string;
}

/** An error in the shape Anthropic's API uses, so the app reads every error the same way. */
export const error = (status: number, type: string, message: string) => Response.json({ type: "error", error: { type, message } }, { status });
