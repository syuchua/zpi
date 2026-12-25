import { defineConfig } from "@cloudflare/config";

export default defineConfig({
  worker: {
    name: "zpi-site",
    compatibilityDate: "2026-12-06",
    assets: {
      htmlHandling: "auto-trailing-slash",
      notFoundHandling: "404-page",
    },
    domains: ["zpiagent.com", "zpi.yuchu.me"],
    observability: {
      enabled: true,
      logs: {
        enabled: true,
        headSamplingRate: 1,
        invocationLogs: true,
      },
      traces: {
        enabled: true,
        headSamplingRate: 1,
      },
    },
  },
});
