import { bindings, defineConfig } from "cf/config";
import { TEST_ROOT_CA } from "./test/apple-test-ca/root.ts";

// Oscuru's server (README.md): Apple IDs, their credits, and the assistant's requests, passed on to AI
// Gateway as they come. Deploy with `npx cf deploy`.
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
    // Our own error lines only, which name no one: no invocation logs, which would keep each
    // request's details (its headers and where it came from) for days.
    observability: { enabled: true, logs: { invocationLogs: false } },
    env: {
      // Purchases and what each Apple ID has spent. Created by the first deploy; the Worker makes its tables.
      DB: bindings.d1({ id: "ea3414bc-383f-4a98-82dd-472746eb19f4", name: "oscuru" }),
      // Cloudflare's API for the account: the endpoint requests are passed on to (/ai/v1/responses, for
      // every provider's models), and AI Gateway's logs, which say what each request cost.
      CF_API: bindings.text(mode === "test" ? "http://127.0.0.1:8788/client/v4/accounts/test" : "https://api.cloudflare.com/client/v4/accounts/a2047fb96c8e91b553464cd17db67b97"),
      // A token that may call models (Workers AI: Read, AI Gateway: Run) and read the gateway's logs (AI Gateway: Read).
      CF_API_TOKEN: mode === "test" ? bindings.text("test-api-token") : bindings.secret(),
      // The gateway requests go through: its provider keys, its logs.
      GATEWAY_ID: bindings.text("oscuru"),
      // The model every request is given: an alias on the gateway, so which model answers (or which set
      // of models, and how one is picked) is changed in Cloudflare's dashboard, with no deploy and no app
      // release. Any name AI Gateway knows works here ("openai/gpt-6.2-sol", "cloudflare/auto").
      MODEL: bindings.text("custom/oscuru"),
      // The credits every Apple ID starts with, so the assistant can be tried before buying (a hundred to the US
      // dollar: 100 is $1 of model use). Given the first time the server sees an Apple ID and kept at what it was
      // then, so a new amount is for Apple IDs that arrive after it, and amounts can be compared (server/README.md).
      // The test mode's is its own, which the end-to-end test expects.
      STARTING_CREDITS: bindings.text(mode === "test" ? "50" : "100"),
      APPLE_TEST_ROOT_CA: mode === "test" && bindings.text(TEST_ROOT_CA),
    },
  },
}));
