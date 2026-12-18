import { resolve } from "node:path";
import { defineConfig } from "vite";
import { cloudflare } from "@cloudflare/vite-plugin";

export default defineConfig({
  plugins: [cloudflare()],
  build: {
    rollupOptions: {
      input: {
        main: resolve(__dirname, "index.html"),
        docs: resolve(__dirname, "docs/index.html"),
        benchmarks: resolve(__dirname, "benchmarks/index.html"),
        changelog: resolve(__dirname, "changelog/index.html"),
        playground: resolve(__dirname, "playground/index.html"),
      },
    },
  },
});
