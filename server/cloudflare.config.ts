import { bindings, defineConfig } from "cf/config";
import { TEST_ROOT_CA } from "./test/apple-test-ca/root.ts";

// Oscuru's server (README.md): Apple IDs, their credits, and the assistant's requests to the model the
// server chooses, through Cloudflare's unified API and AI Gateway. Deploy with `npx cf deploy`.
// `cf dev --mode test` also trusts a test certificate authority, so the end-to-end test can sign
// fake App Store data, and sends model requests (and asks for their logs) to a fake API the test runs on port 8788.
export default defineConfig(({ mode }) => ({
  accountId: "a2047fb96c8e91b553464cd17db67b97",
  worker: {
    name: "oscuru-server",
    entrypoint: "src/index.ts",
    compatibilityDate: "2026-10-01",
    compatibilityFlags: ["nodejs_compat"],
    // Our own domain: the app has it compiled in, so the server can move without an app release.
    // Not in local test mode: the dev server would rewrite requests to it.
    domains: mode === "test" ? [] : ["api.oscuru.com"],
    workersDev: false,
    previewUrls: false,
    observability: { enabled: true },
    env: {
      // Purchases and what each Apple ID has spent. Created on the first deploy; the Worker makes its tables.
      DB: bindings.d1({ name: "oscuru" }),
      // Cloudflare's API for the account: the unified chat completions API (one OpenAI-style API for
      // every provider's models) and AI Gateway's logs, which say what each request cost.
      CF_API: bindings.text(mode === "test" ? "http://127.0.0.1:8788/client/v4/accounts/test" : "https://api.cloudflare.com/client/v4/accounts/a2047fb96c8e91b553464cd17db67b97"),
      // The gateway requests go through: its logs, its dynamic routes, its provider keys (or Unified Billing).
      GATEWAY_ID: bindings.text("oscuru"),
      // The model every request uses. A dynamic route picks the model, and its fallbacks, in the
      // gateway's dashboard, with no deploy; a model name ("openai/gpt-6.2-sol") works too.
      MODEL: bindings.text("dynamic/oscuru"),
      // When the app summarizes older messages: no more than the smallest window MODEL can mean.
      CONTEXT_WINDOW: bindings.text("200000"),
      // A Cloudflare API token that may use Workers AI and read AI Gateway's logs, set once with `cf workers secrets`.
      CF_API_TOKEN: mode === "test" ? bindings.text("test-api-token") : bindings.secret(),
      APPLE_TEST_ROOT_CA: mode === "test" && bindings.text(TEST_ROOT_CA),
    },
  },
}));
