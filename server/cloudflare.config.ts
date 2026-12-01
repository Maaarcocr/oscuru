import { bindings, defineConfig } from "cf/config";
import { TEST_ROOT_CA } from "./test/apple-test-ca/root.ts";

// Oscuru's server (README.md): Apple IDs, their credits, and the assistant's requests to the model the
// server chooses, through AI Gateway. Deploy with `npx cf deploy`.
// `cf dev --mode test` runs the same Worker for the end-to-end test: it trusts a test certificate
// authority, so the test can sign fake App Store data, and test/worker.ts stands in for the AI binding,
// sending model requests and log lookups to a fake gateway the test runs on port 8788.
export default defineConfig(({ mode }) => ({
  accountId: "a2047fb96c8e91b553464cd17db67b97",
  worker: {
    name: "oscuru-server",
    entrypoint: mode === "test" ? "test/worker.ts" : "src/index.ts",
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
      // Models through AI Gateway, and the gateway's logs (what each request cost), as the account
      // itself: no API token to make, store or rotate.
      AI: mode !== "test" && bindings.ai(),
      // The gateway requests go through: its routes, its provider keys (or Unified Billing), its logs.
      GATEWAY_ID: bindings.text("oscuru"),
      // The model every request uses: a dynamic route, which picks the model and its fallbacks in the
      // gateway's dashboard, with no deploy. Keep a route even for one model: it takes the OpenAI shape
      // for every provider, where a model named directly takes its provider's own (README.md).
      MODEL: bindings.text("dynamic/oscuru"),
      // When the app summarizes older messages: no more than the smallest window MODEL can mean.
      CONTEXT_WINDOW: bindings.text("200000"),
      APPLE_TEST_ROOT_CA: mode === "test" && bindings.text(TEST_ROOT_CA),
      FAKE_GATEWAY: mode === "test" && bindings.text("http://127.0.0.1:8788"),
    },
  },
}));
