import skillText from "../../skills/countersign/SKILL.md";

/**
 * Publica la skill para agentes según el descubrimiento de Agent Skills 0.2.0:
 * `npx skills add countersign.slimes.dev` la instala en Claude Code, Codex,
 * Cursor, Gemini CLI, Antigravity y otros.
 */
const INDEX_PATH = "/.well-known/agent-skills/index.json";
const SKILL_PATH = "/.well-known/agent-skills/countersign/SKILL.md";

export function isSkillPath(pathname: string): boolean {
  return pathname === INDEX_PATH || pathname === SKILL_PATH;
}

export async function handleSkill(request: Request, baseHeaders: Headers): Promise<Response> {
  const headers = new Headers(baseHeaders);
  const bytes = new TextEncoder().encode(skillText);
  let body: string | Uint8Array = bytes;
  if (new URL(request.url).pathname === INDEX_PATH) {
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
    const hex = Array.from(hash, (byte) => byte.toString(16).padStart(2, "0")).join("");
    body = JSON.stringify({
      $schema: "https://schemas.agentskills.io/discovery/0.2.0/schema.json",
      skills: [
        {
          name: "countersign",
          type: "skill-md",
          description: /^description: (.+)$/m.exec(skillText)?.[1] ?? "",
          url: SKILL_PATH,
          digest: `sha256:${hex}`,
        },
      ],
    });
    headers.set("content-type", "application/json; charset=utf-8");
  } else {
    headers.set("content-type", "text/markdown; charset=utf-8");
  }
  return new Response(request.method === "HEAD" ? null : body, { headers });
}
