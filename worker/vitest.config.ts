import { cloudflareTest } from "@cloudflare/vitest-pool-workers";
import { defineConfig } from "vitest/config";
import { fakeServiceAccount } from "./test/fake-service-account.ts";

export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.jsonc" },
      miniflare: {
        bindings: {
          ENROLL_TOKEN: "enroll-token-falso-de-pruebas",
          FCM_SERVICE_ACCOUNT: fakeServiceAccount(),
        },
      },
    }),
  ],
  test: {
    include: ["test/**/*.test.ts"],
    server: {
      deps: {
        inline: true,
      },
    },
  },
  server: {
    fs: {
      allow: [".."],
    },
  },
});
