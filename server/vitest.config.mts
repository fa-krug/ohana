import { configDefaults, defineConfig } from "vitest/config";
import { resolve } from "node:path";

export default defineConfig({
  resolve: {
    alias: {
      // import.meta.dirname keeps this working when Vite loads configs natively
      // (vitest.config.mts is ESM, where __dirname does not exist).
      "@": resolve(import.meta.dirname, "."),
    },
  },
  test: {
    globals: true,
    environment: "node",
    // `next build` emits a traced copy of the source (incl. *.test.* files) under
    // .next/standalone; without this exclude vitest discovers every test twice.
    exclude: [...configDefaults.exclude, "**/.next/**"],
  },
});
