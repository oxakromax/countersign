import { env, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";

describe("smoke", () => {
  it("responds on unknown path with security headers", async () => {
    const response = await SELF.fetch("https://example.test/nope");
    expect(response.status).toBe(404);
    expect(response.headers.get("cache-control")).toBe("no-store, no-transform");
    expect(response.headers.get("x-content-type-options")).toBe("nosniff");
    expect(env.MAILBOX).toBeDefined();
  });
});
