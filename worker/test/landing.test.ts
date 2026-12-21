import { describe, expect, it } from "vitest";
import { CSIGN_TARGETS, type CsignRelease } from "../src/csign";
import { installText, type Language } from "../src/install-text";
import type { Release } from "../src/install";
import { fill, groupHex, landingPage } from "../src/landing";

const ORIGIN = "https://countersign.slimes.dev";
const LANGUAGES: Language[] = ["es", "en", "pt"];

const release: Release = {
  key: "countersign-1.4.2-42-abcdef12.apk",
  version: "1.4.2",
  versionCode: 42,
  size: 38_400_000,
  sha256: "ab".repeat(32),
  certSha256: "cd".repeat(32),
};

const csign: CsignRelease = {
  version: "0.9.1",
  files: Object.fromEntries(
    CSIGN_TARGETS.map((target, i) => [
      target,
      { key: `csign-0.9.1-${target}-abcdef12`, size: 1000, sha256: `${i}a`.repeat(32) },
    ]),
  ) as CsignRelease["files"],
};

function plain(html: string): string {
  return html.replace(/<[^>]*>/g, "");
}

// Textos que solo aparecen en los estados sin versión o sin csign (ver DISENO.md).
const ONLY_WITHOUT_VERSION = new Set([
  "noRelease",
  "buildFromSource",
  "csignMissing",
  "installTitleShort",
  "installPending",
]);

describe("landingPage", () => {
  for (const language of LANGUAGES) {
    it(`con versión: ${language} muestra idioma, selector, versión, huellas, comandos y todos los textos`, () => {
      const text = installText(language);
      const html = landingPage(text, language, release, csign, ORIGIN);

      expect(html).toContain(`<html lang="${language}">`);
      expect(html).toContain(`<meta name="description" content="${text.description}">`);
      expect(html).toContain(`<title>${text.title}</title>`);

      for (const code of LANGUAGES) expect(html).toContain(`href="?lang=${code}"`);
      const current = html.match(/<a href="\?lang=[a-z]+"[^>]*aria-current="true"[^>]*>/g) ?? [];
      expect(current).toHaveLength(1);
      expect(current[0]).toContain(`?lang=${language}`);
      expect(html.match(/aria-current="true"/g)).toHaveLength(1);

      expect(html).toContain(release.version);
      expect(html).toContain(csign.version);
      expect(plain(html)).toContain(
        text.version(release.version, Math.round(release.size / 1e6)),
      );
      expect(html).toContain(text.verifyApk(release.version));
      expect(html).toContain(text.csignManual(csign.version));

      for (const hash of [
        release.sha256,
        release.certSha256,
        ...Object.values(csign.files).map((file) => file.sha256),
      ]) {
        expect(html).toContain(groupHex(hash));
      }
      for (const target of CSIGN_TARGETS) {
        expect(html).toContain(`href="/csign-${target}${target.startsWith("windows") ? ".exe" : ""}"`);
      }

      const commands = plain(html);
      expect(commands).toContain(`curl -fsSL ${ORIGIN}/install.sh | sh`);
      expect(commands).toContain(`irm ${ORIGIN}/install.ps1 | iex`);
      expect(commands).toContain(`csign emparejar --url ${ORIGIN}`);
      expect(commands).toContain(`npx skills add ${new URL(ORIGIN).host} -g`);

      for (const [key, value] of Object.entries(text)) {
        if (typeof value !== "string") continue;
        if (ONLY_WITHOUT_VERSION.has(key)) continue;
        expect(html, `falta el texto ${key}`).toContain(fill(value));
      }
    });

    it(`sin versión: ${language} contiene noRelease y no enlaza el APK`, () => {
      const text = installText(language);
      const html = landingPage(text, language, null, null, ORIGIN);
      expect(html).toContain(text.noRelease);
      expect(html).toContain(fill(text.buildFromSource));
      expect(html).toContain(fill(text.csignMissing));
      expect(html).toContain(text.installTitleShort);
      expect(html).toContain(text.installPending);
      expect(html).not.toContain('href="/countersign.apk"');
      expect(html).not.toContain("install.sh");
      expect(html).not.toContain("<details");
    });

    it(`estados intermedios: ${language}`, () => {
      const text = installText(language);

      const onlyRelease = landingPage(text, language, release, null, ORIGIN);
      expect(onlyRelease).toContain('href="/countersign.apk"');
      expect(onlyRelease).toContain(fill(text.csignMissing));
      expect(onlyRelease).toContain(text.installPending);
      expect(onlyRelease).not.toContain("install.sh");
      expect(onlyRelease).toContain(text.verifyApk(release.version));
      expect(onlyRelease).not.toContain(text.csignManual(csign.version));

      const onlyCsign = landingPage(text, language, null, csign, ORIGIN);
      expect(onlyCsign).toContain(text.noRelease);
      expect(onlyCsign).not.toContain('href="/countersign.apk"');
      expect(plain(onlyCsign)).toContain(`curl -fsSL ${ORIGIN}/install.sh | sh`);
      expect(onlyCsign).toContain(text.csignManual(csign.version));
      expect(onlyCsign).not.toContain(text.verifyApk(release.version));
    });
  }

  it("la salida no lleva JavaScript ni recursos externos y pesa menos de 40 000 bytes", () => {
    for (const language of LANGUAGES) {
      for (const [r, c] of [
        [release, csign],
        [null, null],
      ] as const) {
        const html = landingPage(installText(language), language, r, c, ORIGIN);
        expect(html).not.toMatch(/<script/i);
        expect(html).not.toMatch(/\bon[a-z]+\s*=/i);
        expect(html).not.toContain("@import");
        for (const match of html.matchAll(/url\(([^)]*)\)/gi)) {
          expect(match[1]?.trim().startsWith("data:")).toBe(true);
        }
        expect(html).not.toMatch(/<link[^>]*rel=["']stylesheet/i);
        expect(html).not.toContain('<img src="http');
        expect(new TextEncoder().encode(html).length).toBeLessThan(40_000);
      }
    }
  });

  it("escapa los valores dinámicos", () => {
    const evilRelease: Release = { ...release, version: '1.0.0<x>"&' };
    const evilCsign: CsignRelease = {
      ...csign,
      version: "2.0.0<img src=x onerror=alert(1)>",
    };
    const html = landingPage(installText("en"), "en", evilRelease, evilCsign, ORIGIN);
    expect(html).not.toContain("<x>");
    expect(html).not.toContain("<img src=x");
    expect(html).toContain("1.0.0&lt;x&gt;&quot;&amp;");
    expect(html).toContain("2.0.0&lt;img src=x onerror=alert(1)&gt;");
  });
});
