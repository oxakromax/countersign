import { env } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import { requestLanguage } from "../src/lang";
import type { Language } from "../src/install-text";
import { CSIGN_RELEASE_KEY } from "../src/csign";
import { RELEASE_KEY } from "../src/install";
import { api } from "./helpers";

function url(path: string): URL {
  return new URL(`https://worker.test${path}`);
}

describe("requestLanguage", () => {
  it("acepta ?lang= exacto en es, en o pt y gana a Accept-Language", () => {
    const cases: [string, string | null, Language][] = [
      ["/?lang=es", "en", "es"],
      ["/?lang=en", "es", "en"],
      ["/?lang=pt", "es", "pt"],
      ["/?lang=pt", null, "pt"],
    ];
    for (const [path, header, language] of cases) {
      expect(requestLanguage(url(path), header)).toBe(language);
    }
  });

  it("ignora valores que no sean exactamente es, en o pt y cae a Accept-Language", () => {
    for (const value of ["fr", "ES", "PT", "es-CL", "es%20", "%20es", "", "espanol", "e".repeat(512)]) {
      const path = `/?lang=${value}`;
      expect(requestLanguage(url(path), "es-CL,es;q=0.9")).toBe("es");
      expect(requestLanguage(url(path), "pt-BR")).toBe("pt");
    }
  });

  it("con varios lang usa solo el primero", () => {
    expect(requestLanguage(url("/?lang=en&lang=pt"), "es")).toBe("en");
    expect(requestLanguage(url("/?lang=fr&lang=pt"), "es")).toBe("es");
    expect(requestLanguage(url("/?lang=pt&lang=en"), "es")).toBe("pt");
  });

  it("sin ?lang= se comporta como Accept-Language", () => {
    expect(requestLanguage(url("/"), null)).toBe("en");
    expect(requestLanguage(url("/"), "")).toBe("en");
    expect(requestLanguage(url("/"), "fr-FR,de;q=0.8")).toBe("en");
    expect(requestLanguage(url("/"), "es-CL,es;q=0.9")).toBe("es");
    expect(requestLanguage(url("/"), "pt-BR,pt;q=0.9,en;q=0.8")).toBe("pt");
  });
});

describe("idioma en la landing", () => {
  beforeEach(async () => {
    if (env.DOWNLOADS !== undefined) await env.DOWNLOADS.delete([RELEASE_KEY, CSIGN_RELEASE_KEY]);
  });

  it("?lang=pt con Accept-Language: es responde en portugués", async () => {
    const page = await api("/?lang=pt", { headers: { "accept-language": "es" } });
    expect(page.status).toBe(200);
    expect(page.headers.get("content-language")).toBe("pt");
    expect(page.headers.get("vary")).toBe("accept-language");
    const html = await page.text();
    expect(html).toContain('<html lang="pt">');
  });

  it("?lang=xx con Accept-Language: es responde en español", async () => {
    const page = await api("/?lang=xx", { headers: { "accept-language": "es" } });
    expect(page.status).toBe(200);
    expect(page.headers.get("content-language")).toBe("es");
    expect(page.headers.get("vary")).toBe("accept-language");
    const html = await page.text();
    expect(html).toContain('<html lang="es">');
  });
});
