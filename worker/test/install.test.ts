import { env } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import { parseRelease, RELEASE_KEY } from "../src/install";
import { api } from "./helpers";

const APK = new TextEncoder().encode("contenido falso de un APK");
const release = {
  key: "countersign-1.2.3-2001-abcdef12.apk",
  version: "1.2.3",
  size: APK.length,
  sha256: "ab".repeat(32),
  certSha256: "cd".repeat(32),
};

function bucket(): R2Bucket {
  if (env.DOWNLOADS === undefined) throw new Error("falta DOWNLOADS");
  return env.DOWNLOADS;
}

async function publish(manifest: unknown = release): Promise<void> {
  await bucket().put(release.key, APK);
  await bucket().put(RELEASE_KEY, JSON.stringify(manifest));
}

describe("instalación", () => {
  beforeEach(async () => {
    await bucket().delete([release.key, RELEASE_KEY]);
  });

  it("sin versión publicada lo dice y no ofrece descarga", async () => {
    const page = await api("/");
    expect(page.status).toBe(200);
    const html = await page.text();
    expect(html).toContain("Todavía no hay una versión publicada");
    expect(html).not.toContain('href="/countersign.apk"');
    expect((await api("/countersign.apk")).status).toBe(404);
  });

  it("muestra versión, huellas y el comando con su propio origen", async () => {
    await publish();
    const page = await api("/");
    expect(page.headers.get("content-type")).toBe("text/html; charset=utf-8");
    expect(page.headers.get("content-security-policy")).toContain("default-src 'none'");
    expect(page.headers.get("x-content-type-options")).toBe("nosniff");
    const html = await page.text();
    expect(html).toContain('href="/countersign.apk"');
    expect(html).toContain("Versión 1.2.3");
    expect(html.replaceAll(" ", "")).toContain(release.sha256);
    expect(html.replaceAll(" ", "")).toContain(release.certSha256);
    expect(html).toContain("csign emparejar --url https://worker.test<");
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
    ]) {
      expect(parseRelease(bad)).toBeNull();
    }
    await publish({ ...release, version: "<b>1</b>" });
    expect(await (await api("/")).text()).toContain("Todavía no hay una versión publicada");
    expect((await api("/countersign.apk")).status).toBe(404);
  });
});
