import type { Env } from "../src/http";
import worker from "../src/index";

// The Worker as `cf dev --mode test` runs it (cloudflare.config.ts), for the end-to-end test. The AI
// binding always reaches Cloudflare, so it is replaced by a stand-in that makes the same two calls the
// server makes, a model request and a log lookup, to the fake gateway the test runs (test/e2e.mjs).
export default {
  fetch: (request: Request, env: Env & { FAKE_GATEWAY: string }, ctx: ExecutionContext) =>
    worker.fetch(request, { ...env, AI: fakeAI(env.FAKE_GATEWAY) }, ctx),
};

function fakeAI(base: string): Ai {
  const ai = {
    // The binding sends the inputs and options as JSON and the extra headers as headers, and with
    // returnRawResponse hands back the gateway's response as it came.
    run: (model: string, inputs: object, { extraHeaders, ...options }: AiOptions) =>
      fetch(`${base}/run`, {
        method: "POST",
        headers: { ...(extraHeaders as Record<string, string>), "content-type": "application/json" },
        body: JSON.stringify({ model, inputs, options }),
      }),
    gateway: (id: string) => ({
      async getLog(logId: string): Promise<AiGatewayLog> {
        const response = await fetch(`${base}/gateways/${id}/logs/${logId}`);
        if (!response.ok) throw new Error(`Log Not Found: ${logId}`);
        return ((await response.json()) as { result: AiGatewayLog }).result;
      },
    }),
  };
  return ai as unknown as Ai;
}
