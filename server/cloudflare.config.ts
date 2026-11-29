import { bindings, defineConfig } from "cf/config";
import { TEST_ROOT_CA } from "./test/apple-test-ca/root.ts";

// Oscuru's server (README.md): Apple IDs, their credits, and the assistant's requests to Claude
// through AI Gateway. Deploy with `npx cf deploy`.
// `cf dev --mode test` also trusts a test certificate authority, so the end-to-end test can sign
// fake App Store data, and sends model requests to a fake gateway the test runs on port 8788.
export default defineConfig(({ mode }) => ({
  accountId: "a2047fb96c8e91b553464cd17db67b97",
  worker: {
    name: "oscuru-server",
    entrypoint: "src/index.ts",
    compatibilityDate: "2026-10-01",
    compatibilityFlags: ["nodejs_compat"],
    workersDev: true,
    previewUrls: false,
    observability: { enabled: true },
    env: {
      // Purchases and what each Apple ID has spent. Created on the first deploy; the Worker makes its tables.
      DB: bindings.d1({ name: "oscuru" }),
      // AI Gateway's Anthropic endpoint. The gateway holds the Anthropic key (or uses Unified Billing).
      GATEWAY_URL: bindings.text(
        mode === "test" ? "http://127.0.0.1:8788/anthropic" : "https://gateway.ai.cloudflare.com/v1/a2047fb96c8e91b553464cd17db67b97/oscuru/anthropic",
      ),
      // A Cloudflare API token that may only run AI Gateway, set once with `cf workers secrets`.
      AIG_TOKEN: mode === "test" ? bindings.text("test-gateway-token") : bindings.secret(),
      APPLE_TEST_ROOT_CA: mode === "test" && bindings.text(TEST_ROOT_CA),
    },
  },
}));
