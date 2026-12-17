import { defineConfig } from "@cloudflare/config";

export default defineConfig({
  worker: {
    name: "zpi-wasm-poc",
    compatibilityDate: "2026-12-06",
    entrypoint: "./src/index.js",
    workersDev: true,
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
