import { describe, expect, it } from "vitest";
import { api } from "./helpers";

const INDEX = "/.well-known/agent-skills/index.json";

describe("skill para agentes", () => {
  it("el índice apunta a la skill y su huella coincide con lo que se entrega", async () => {
    const response = await api(INDEX);
    expect(response.headers.get("content-type")).toBe("application/json; charset=utf-8");
    const { $schema, skills } = await response.json<{
      $schema: string;
      skills: { name: string; type: string; description: string; url: string; digest: string }[];
    }>();
    expect($schema).toBe("https://schemas.agentskills.io/discovery/0.2.0/schema.json");
    expect(skills).toHaveLength(1);
    const skill = skills[0]!;
    expect(skill).toMatchObject({ name: "countersign", type: "skill-md" });
    expect(skill.description.length).toBeGreaterThan(50);
    expect(skill.description.length).toBeLessThanOrEqual(1024);

    const bytes = await (await api(skill.url)).arrayBuffer();
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
    const hex = Array.from(hash, (byte) => byte.toString(16).padStart(2, "0")).join("");
    expect(skill.digest).toBe(`sha256:${hex}`);
    expect(new TextDecoder().decode(bytes)).toMatch(/^---\nname: countersign\ndescription: /);
  });

  it("solo se lee, y no hay nada más en esa carpeta", async () => {
    const post = await api(INDEX, { method: "POST", body: "x" });
    expect(post.status).toBe(405);
    expect(await (await api(INDEX, { method: "HEAD" })).text()).toBe("");
    for (const path of ["/.well-known/agent-skills/", "/.well-known/agent-skills/otra/SKILL.md"]) {
      expect((await api(path)).status).toBe(404);
    }
  });
});
