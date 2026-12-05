import { defineConfig } from "cf/config";

// oscuru.com (README.md): the privacy policy, the support page and a home page, served by a small
// Worker on the same account as the server. Deploy with `npx cf deploy` from this folder.
export default defineConfig({
  accountId: "a2047fb96c8e91b553464cd17db67b97",
  worker: {
    name: "oscuru-site",
    entrypoint: "src/index.ts",
    compatibilityDate: "2026-10-01",
    domains: ["oscuru.com", "www.oscuru.com"],
    workersDev: false,
    previewUrls: false,
    // No request logs: the pages are the same for everyone, and who reads them is no one's business.
    observability: { enabled: false },
  },
});
