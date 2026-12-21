import { env, SELF } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import { installText, pickLanguage, type Language } from "../src/install-text";
import { CSIGN_RELEASE_KEY, CSIGN_TARGETS, parseCsignRelease } from "../src/csign";
import { parseRelease, RELEASE_KEY } from "../src/install";
import { api } from "./helpers";

const APK = new TextEncoder().encode("contenido falso de un APK");
const release = {
  key: "countersign-1.2.3-2001-abcdef12.apk",
  version: "1.2.3",
  versionCode: 2001,
  size: APK.length,
  sha256: "ab".repeat(32),
  certSha256: "cd".repeat(32),
};

const SPANISH = { headers: { "accept-language": "es-CL,es;q=0.9" } };

function plain(html: string): string {
  return html.replace(/<[^>]*>/g, "");
}

function bucket(): R2Bucket {
  if (env.DOWNLOADS === undefined) throw new Error("falta DOWNLOADS");
  return env.DOWNLOADS;
}

async function publish(manifest: unknown = release): Promise<void> {
  await bucket().put(release.key, APK);
  await bucket().put(RELEASE_KEY, JSON.stringify(manifest));
}

const CSIGN = new TextEncoder().encode("binario falso de csign");
const csignRelease = {
  version: "1.2.3",
  files: Object.fromEntries(
    CSIGN_TARGETS.map((target, i) => [
      target,
      { key: `csign-1.2.3-${target}-abcdef12`, size: CSIGN.length, sha256: `${i}a`.repeat(32) },
    ]),
  ),
};

async function publishCsign(manifest: unknown = csignRelease): Promise<void> {
  for (const file of Object.values(csignRelease.files)) await bucket().put(file.key, CSIGN);
  await bucket().put(CSIGN_RELEASE_KEY, JSON.stringify(manifest));
}

describe("instalación", () => {
  beforeEach(async () => {
    await bucket().delete([release.key, RELEASE_KEY, CSIGN_RELEASE_KEY]);
  });

  it("sin versión publicada lo dice y no ofrece descarga", async () => {
    const page = await api("/", SPANISH);
    expect(page.status).toBe(200);
    const html = await page.text();
    expect(html).toContain("Todavía no hay una versión publicada");
    expect(html).not.toContain('href="/countersign.apk"');
    expect((await api("/countersign.apk")).status).toBe(404);
  });

  it("muestra versión, huellas y el comando con su propio origen", async () => {
    await publish();
    await publishCsign();
    const page = await api("/", SPANISH);
    expect(page.headers.get("content-type")).toBe("text/html; charset=utf-8");
    expect(page.headers.get("content-security-policy")).toContain("default-src 'none'");
    expect(page.headers.get("cache-control")).toContain("no-transform");
    expect(page.headers.get("x-content-type-options")).toBe("nosniff");
    const html = await page.text();
    expect(html).toContain('href="/countersign.apk"');
    expect(html).toContain("Versión 1.2.3");
    expect(html.replaceAll(" ", "")).toContain(release.sha256);
    expect(html.replaceAll(" ", "")).toContain(release.certSha256);
    expect(plain(html)).toContain("csign emparejar --url https://worker.test");
  });

  it("publica enlaces y comandos con https aunque la página llegue por http", async () => {
    await publish();
    await publishCsign();
    const page = await SELF.fetch("http://worker.test/", SPANISH);
    const html = await page.text();
    expect(plain(html)).toContain("csign emparejar --url https://worker.test");
    expect(plain(html)).toContain("curl -fsSL https://worker.test/install.sh | sh");
    expect(plain(html)).toContain("irm https://worker.test/install.ps1 | iex");
    expect(html).not.toContain("http://worker.test");
    for (const path of ["/install.sh", "/install.ps1"]) {
      const script = await (await SELF.fetch(`http://worker.test${path}`)).text();
      expect(script).toContain("https://worker.test/csign-");
      expect(script).not.toContain("http://worker.test");
    }
    // En el propio equipo (`wrangler dev`) se queda con http.
    const local = await (await SELF.fetch("http://localhost:8787/", SPANISH)).text();
    expect(plain(local)).toContain("csign emparejar --url http://localhost:8787");
  });

  it("responde en el idioma del navegador", async () => {
    const cases: [string | null, Language][] = [
      [null, "en"],
      ["", "en"],
      ["fr-FR,de;q=0.8", "en"],
      ["pt-BR,pt;q=0.9,en;q=0.8", "pt"],
      ["es-419", "es"],
      ["en;q=0.5, ES;q=0.9", "es"],
      ["es;q=0, pt;q=0.1", "pt"],
      ["constructor,__proto__", "en"],
    ];
    for (const [header, language] of cases) expect(pickLanguage(header)).toBe(language);
    await publish();
    await publishCsign();
    for (const language of ["es", "en", "pt"] as const) {
      const page = await api("/", { headers: { "accept-language": language } });
      expect(page.headers.get("content-language")).toBe(language);
      expect(page.headers.get("vary")).toBe("accept-language");
      const html = await page.text();
      expect(html).toContain(`<html lang="${language}">`);
      const text = installText(language);
      // Claves que la página actual de `src/install.ts` ya muestra.
      const rendered = [
        "title",
        "intro",
        "download",
        "verifyTitle",
        "fileHash",
        "certHash",
        "csignTitle",
        "csignIntro",
        "csignLinux",
        "csignWindows",
        "csignNote",
        "installTitle",
        "openFile",
        "showQr",
        "scan",
        "update",
        "agentTitle",
        "agentIntro",
        "agentNote",
      ] as const;
      for (const key of rendered) {
        expect(html).toContain(text[key]);
      }
      expect(text.noRelease).not.toBe("");
      expect(html).toContain(text.version("1.2.3", 0));
    }
  });

  it("entrega el APK completo, por partes y solo las cabeceras", async () => {
    await publish();
    const full = await api("/countersign.apk");
    expect(full.status).toBe(200);
    expect(full.headers.get("content-type")).toBe("application/vnd.android.package-archive");
    expect(full.headers.get("content-disposition")).toContain("countersign-1.2.3.apk");
    expect(new Uint8Array(await full.arrayBuffer())).toEqual(APK);

    const part = await api("/countersign.apk", { headers: { range: "bytes=4-9" } });
    expect(part.status).toBe(206);
    expect(part.headers.get("content-range")).toBe(`bytes 4-9/${APK.length}`);
    expect(new Uint8Array(await part.arrayBuffer())).toEqual(APK.slice(4, 10));

    const head = await api("/countersign.apk", { method: "HEAD" });
    expect(head.status).toBe(200);
    expect(head.headers.get("content-length")).toBe(String(APK.length));
  });

  it("no acepta escrituras ni expone otros objetos del bucket", async () => {
    await publish();
    for (const path of ["/", "/countersign.apk"]) {
      const response = await api(path, { method: "POST", body: "x" });
      expect(response.status).toBe(405);
      expect(response.headers.get("allow")).toBe("GET, HEAD");
    }
    expect((await api(`/${RELEASE_KEY}`)).status).toBe(404);
    expect((await api(`/${release.key}`)).status).toBe(404);
  });

  it("rechaza un manifiesto alterado", async () => {
    expect(parseRelease(release)).toEqual(release);
    for (const bad of [
      null,
      { ...release, key: "../secreto" },
      { ...release, key: RELEASE_KEY },
      { ...release, version: '1.0"><script>' },
      { ...release, size: 0 },
      { ...release, sha256: "AB".repeat(32) },
      { ...release, certSha256: undefined },
      { ...release, versionCode: 0 },
      { ...release, versionCode: -3 },
      { ...release, versionCode: 1.5 },
      { ...release, versionCode: "2001" },
      { ...release, versionCode: null },
    ]) {
      expect(parseRelease(bad)).toBeNull();
    }
    await publish({ ...release, version: "<b>1</b>" });
    expect(await (await api("/", SPANISH)).text()).toContain("Todavía no hay una versión publicada");
    expect((await api("/countersign.apk")).status).toBe(404);
  });

  it("conserva los manifiestos viejos sin versionCode", () => {
    const { versionCode: _omit, ...legacy } = release;
    expect(parseRelease(legacy)).toEqual(legacy);
  });

  it("publica la ficha JSON de la versión vigente sin la clave de R2", async () => {
    await publish();
    const response = await api("/countersign.json");
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("application/json");
    expect(response.headers.get("cache-control")).toBe("public, max-age=300, no-transform");
    expect(response.headers.get("x-content-type-options")).toBe("nosniff");
    const text = await response.text();
    expect(JSON.parse(text)).toEqual({
      version: "1.2.3",
      versionCode: 2001,
      size: APK.length,
      sha256: release.sha256,
      certSha256: release.certSha256,
      url: "/countersign.apk",
    });
    expect(text).not.toContain(release.key);
    const head = await api("/countersign.json", { method: "HEAD" });
    expect(head.status).toBe(200);
    expect(head.headers.get("cache-control")).toBe("public, max-age=300, no-transform");
    expect(await head.text()).toBe("");
  });

  it("la ficha JSON responde 404 sin versión, sin versionCode o con manifiesto alterado", async () => {
    expect((await api("/countersign.json")).status).toBe(404);
    const { versionCode: _omit, ...legacy } = release;
    await publish(legacy);
    expect((await api("/countersign.json")).status).toBe(404);
    await publish({ ...release, versionCode: 0 });
    expect((await api("/countersign.json")).status).toBe(404);
  });

  it("la ficha JSON solo admite GET y HEAD", async () => {
    await publish();
    expect((await api("/countersign.json", { method: "POST", body: "{}" })).status).toBe(405);
  });

  it("entrega csign y sus instaladores con las huellas de esa versión", async () => {
    await publishCsign();
    const html = await (await api("/", SPANISH)).text();
    expect(plain(html)).toContain("curl -fsSL https://worker.test/install.sh | sh");
    expect(plain(html)).toContain("irm https://worker.test/install.ps1 | iex");
    for (const path of ["/csign-linux-amd64", "/csign-linux-arm64", "/csign-windows-amd64.exe"]) {
      const file = await api(path);
      expect(file.headers.get("content-disposition")).toBe(
        `attachment; filename="${path.slice(1)}"`,
      );
      expect(new Uint8Array(await file.arrayBuffer())).toEqual(CSIGN);
    }
    for (const [path, system] of [
      ["/install.sh", "linux"],
      ["/install.ps1", "windows"],
    ]) {
      const response = await api(path!);
      expect(response.headers.get("content-type")).toBe("text/plain; charset=utf-8");
      const script = await response.text();
      expect(script).toContain("https://worker.test/csign-");
      expect(script).not.toMatch(/__[A-Z0-9_]+__/);
      // PowerShell 5.1 lee mal lo que no es ASCII.
      expect(script).toMatch(/^[\x00-\x7f]*$/);
      for (const [target, file] of Object.entries(csignRelease.files)) {
        expect(script.includes(file.sha256)).toBe(target.startsWith(system!));
      }
    }
    expect((await api("/install.sh", { method: "POST", body: "x" })).status).toBe(405);
  });

  it("sin csign publicado, o con un manifiesto alterado, no ofrece nada", async () => {
    const bad = [
      { ...csignRelease, version: "1.2.3; rm -rf ~" },
      { ...csignRelease, files: { ...csignRelease.files, "linux-arm64": undefined } },
      {
        ...csignRelease,
        files: {
          ...csignRelease.files,
          "linux-amd64": { ...csignRelease.files["linux-amd64"], sha256: "$(id)" },
        },
      },
    ];
    expect(parseCsignRelease(csignRelease)).toEqual(csignRelease);
    for (const manifest of [null, ...bad]) {
      expect(parseCsignRelease(manifest)).toBeNull();
      if (manifest !== null) await publishCsign(manifest);
      expect(await (await api("/", SPANISH)).text()).not.toContain("install.sh");
      for (const path of ["/install.sh", "/install.ps1", "/csign-linux-amd64"]) {
        expect((await api(path)).status).toBe(404);
      }
    }
  });
});
