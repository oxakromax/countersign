import { installText, type InstallText, type Language } from "./install-text";
import { requestLanguage } from "./lang";
import {
  CSIGN_RELEASE_KEY,
  CSIGN_TARGETS,
  csignDownload,
  csignFileName,
  installScript,
  isCsignPath,
  parseCsignRelease,
  type CsignRelease,
} from "./csign";
import type { Env } from "./mailbox";
import { publicOrigin } from "./origin";

/** Ruta fija del APK vigente; el objeto real cambia de nombre en cada versión. */
export const APK_PATH = "/countersign.apk";
/** Ficha pública de la versión vigente, para que la app sepa si hay una nueva. */
export const INFO_PATH = "/countersign.json";
export const RELEASE_KEY = "publicado.json";

const MAX_RELEASE_BYTES = 4096;

export interface Release {
  key: string;
  version: string;
  /** Ausente en manifiestos viejos: sin él no se publica la ficha JSON. */
  versionCode?: number;
  size: number;
  sha256: string;
  certSha256: string;
}

export interface DownloadFile {
  key: string;
  size: number;
  contentType: string;
  filename: string;
}

function isHex256(value: unknown): value is string {
  return typeof value === "string" && /^[0-9a-f]{64}$/.test(value);
}

export function parseRelease(value: unknown): Release | null {
  if (typeof value !== "object" || value === null) return null;
  const { key, version, versionCode, size, sha256, certSha256 } = value as Record<string, unknown>;
  if (typeof key !== "string" || !/^countersign-[0-9A-Za-z.-]{1,80}\.apk$/.test(key)) return null;
  if (typeof version !== "string" || !/^[0-9]+(\.[0-9]+){1,3}$/.test(version)) return null;
  if (typeof size !== "number" || !Number.isSafeInteger(size) || size <= 0) return null;
  if (!isHex256(sha256) || !isHex256(certSha256)) return null;
  if (versionCode === undefined) return { key, version, size, sha256, certSha256 };
  if (typeof versionCode !== "number" || !Number.isSafeInteger(versionCode) || versionCode <= 0) {
    return null;
  }
  return { key, version, versionCode, size, sha256, certSha256 };
}

async function readManifest<T>(
  bucket: R2Bucket | undefined,
  key: string,
  parse: (value: unknown) => T | null,
): Promise<T | null> {
  const object = await bucket?.get(key);
  if (object === undefined || object === null || object.size > MAX_RELEASE_BYTES) return null;
  try {
    return parse(await object.json());
  } catch {
    return null;
  }
}

export function isInstallPath(pathname: string): boolean {
  return pathname === "/" || pathname === APK_PATH || pathname === INFO_PATH || isCsignPath(pathname);
}

export async function handleInstall(
  request: Request,
  env: Env,
  baseHeaders: Headers,
): Promise<Response> {
  const url = new URL(request.url);
  const head = request.method === "HEAD";
  const bucket = env.DOWNLOADS;

  if (url.pathname === "/") {
    const [release, csign] = await Promise.all([
      readManifest(bucket, RELEASE_KEY, parseRelease),
      readManifest(bucket, CSIGN_RELEASE_KEY, parseCsignRelease),
    ]);
    const headers = new Headers(baseHeaders);
    headers.set("content-type", "text/html; charset=utf-8");
    headers.set(
      "content-security-policy",
      "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; " +
        "form-action 'none'; frame-ancestors 'none'",
    );
    headers.set("referrer-policy", "no-referrer");
    const language = requestLanguage(url, request.headers.get("accept-language"));
    headers.set("content-language", language);
    headers.set("vary", "accept-language");
    return new Response(head ? null : installPage(release, csign, publicOrigin(url), language), {
      headers,
    });
  }

  if (bucket === undefined) return notFound(baseHeaders);
  if (url.pathname === INFO_PATH) {
    const release = await readManifest(bucket, RELEASE_KEY, parseRelease);
    if (release === null || release.versionCode === undefined) return notFound(baseHeaders);
    const headers = new Headers(baseHeaders);
    headers.set("content-type", "application/json");
    headers.set("cache-control", "public, max-age=300");
    const info = {
      version: release.version,
      versionCode: release.versionCode,
      size: release.size,
      sha256: release.sha256,
      certSha256: release.certSha256,
      url: APK_PATH,
    };
    return new Response(head ? null : JSON.stringify(info), { headers });
  }
  if (url.pathname === APK_PATH) {
    const release = await readManifest(bucket, RELEASE_KEY, parseRelease);
    if (release === null) return notFound(baseHeaders);
    const file: DownloadFile = {
      key: release.key,
      size: release.size,
      contentType: "application/vnd.android.package-archive",
      filename: `countersign-${release.version}.apk`,
    };
    return serveFile(request, bucket, file, baseHeaders);
  }

  const csign = await readManifest(bucket, CSIGN_RELEASE_KEY, parseCsignRelease);
  if (csign === null) return notFound(baseHeaders);
  const file = csignDownload(url.pathname, csign);
  if (file !== null) return serveFile(request, bucket, file, baseHeaders);
  const headers = new Headers(baseHeaders);
  headers.set("content-type", "text/plain; charset=utf-8");
  return new Response(head ? null : installScript(url.pathname, csign, publicOrigin(url)), { headers });
}

function notFound(baseHeaders: Headers): Response {
  const headers = new Headers(baseHeaders);
  headers.set("content-type", "application/json; charset=utf-8");
  return new Response(JSON.stringify({ error: "not_found" }), { status: 404, headers });
}

async function serveFile(
  request: Request,
  bucket: R2Bucket,
  file: DownloadFile,
  baseHeaders: Headers,
): Promise<Response> {
  const headers = new Headers(baseHeaders);
  headers.set("content-type", file.contentType);
  headers.set("content-disposition", `attachment; filename="${file.filename}"`);
  headers.set("accept-ranges", "bytes");

  if (request.method === "HEAD") {
    const object = await bucket.head(file.key);
    if (object === null) return notFound(baseHeaders);
    headers.set("etag", object.httpEtag);
    headers.set("content-length", String(object.size));
    return new Response(null, { headers });
  }

  // Con If-Range se manda completo: es válido y evita mezclar dos versiones.
  const range = request.headers.has("range") && !request.headers.has("if-range");
  let object: R2ObjectBody | null;
  try {
    object = await bucket.get(file.key, range ? { range: request.headers } : {});
  } catch (error) {
    if (range && error instanceof Error && error.message.endsWith("(10039)")) {
      headers.delete("content-disposition");
      headers.delete("content-type");
      headers.set("content-range", `bytes */${file.size}`);
      return new Response(null, { status: 416, headers });
    }
    throw error;
  }
  if (object === null) return notFound(baseHeaders);
  headers.set("etag", object.httpEtag);

  const served = object.range;
  if (
    range &&
    served !== undefined &&
    "offset" in served &&
    typeof served.offset === "number" &&
    typeof served.length === "number" &&
    served.length < object.size
  ) {
    const end = served.offset + served.length - 1;
    headers.set("content-range", `bytes ${served.offset}-${end}/${object.size}`);
    headers.set("content-length", String(served.length));
    return new Response(object.body, { status: 206, headers });
  }
  headers.set("content-length", String(object.size));
  return new Response(object.body, { headers });
}

function escapeHtml(text: string): string {
  return text
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function groupHex(hex: string): string {
  return (hex.match(/.{1,8}/g) ?? []).join(" ");
}

const ICON =
  '<svg viewBox="0 0 108 108" width="64" height="64" aria-hidden="true">' +
  '<rect width="108" height="108" rx="24" fill="#27407A"/>' +
  '<g fill="none" stroke="#fff" stroke-linecap="round" stroke-linejoin="round">' +
  '<path d="M75.96,44.32 A24,24 0 1 1 66.07,33.26" stroke-width="5"/>' +
  '<path d="M40,55 L50,65 L76,33" stroke-width="7.5"/></g></svg>';

const STYLE = `
:root{color-scheme:light dark;--bg:#f7f7f5;--sf:#fff;--tx:#1b1d22;--sc:#5a5e68;--ln:#d3d4d1;--pr:#27407a;--op:#fff}
@media (prefers-color-scheme:dark){:root{--bg:#121317;--sf:#1c1e24;--tx:#eceef2;--sc:#a9adb8;--ln:#363943;--pr:#b3c5f5;--op:#13234d}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--tx);font:1rem/1.5 system-ui,sans-serif}
main{max-width:34rem;margin:0 auto;padding:2.5rem 1.25rem}
h1{font-size:1.75rem;line-height:1.2;margin:1rem 0 .5rem}
h2{font-size:1.125rem;margin:2rem 0 .5rem}
p{margin:.5rem 0}
.s{color:var(--sc)}
.b{display:block;margin:1.5rem 0 .5rem;padding:.875rem 1.25rem;min-height:48px;border-radius:999px;background:var(--pr);color:var(--op);font-weight:600;text-align:center;text-decoration:none}
.b:focus-visible{outline:3px solid var(--tx);outline-offset:3px}
ol{padding-left:1.25rem}
li{margin:.5rem 0}
code{font:.875rem/1.5 ui-monospace,monospace;overflow-wrap:anywhere}
pre{margin:.5rem 0;padding:.75rem;background:var(--sf);border:1px solid var(--ln);border-radius:.75rem;white-space:pre-wrap;overflow-wrap:anywhere}
a:not(.b){color:var(--pr)}
summary{padding:.75rem 0;cursor:pointer}
`;

/** Los instaladores de PC; nada si todavía no se publicó `csign`. */
function csignSection(release: CsignRelease | null, origin: string, text: InstallText): string {
  if (release === null) return "";
  const hashes = CSIGN_TARGETS.map(
    (target) =>
      `<p><a href="/${csignFileName(target)}">${csignFileName(target)}</a></p>
<pre>${groupHex(release.files[target].sha256)}</pre>`,
  ).join("\n");
  return `<h2>${text.csignTitle}</h2>
<p>${text.csignIntro}</p>
<p>${text.csignLinux}</p>
<pre>curl -fsSL ${escapeHtml(origin)}/install.sh | sh</pre>
<p>${text.csignWindows}</p>
<pre>irm ${escapeHtml(origin)}/install.ps1 | iex</pre>
<p class="s">${text.csignNote}</p>
<details><summary>${text.csignManual(escapeHtml(release.version))}</summary>
${hashes}
</details>`;
}

function installPage(
  release: Release | null,
  csign: CsignRelease | null,
  origin: string,
  language: Language,
): string {
  const text = installText(language);
  const download =
    release === null
      ? `<p>${text.noRelease}</p>`
      : `<a class="b" href="${APK_PATH}">${text.download}</a>
<p class="s">${text.version(escapeHtml(release.version), Math.round(release.size / 1e6))}</p>`;
  const verify =
    release === null
      ? ""
      : `<h2>${text.verifyTitle}</h2>
<p>${text.fileHash}</p>
<pre>${groupHex(release.sha256)}</pre>
<p>${text.certHash}</p>
<pre>${groupHex(release.certSha256)}</pre>`;
  return `<!doctype html>
<html lang="${language}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex">
<title>${text.title}</title>
<style>${STYLE}</style>
</head>
<body>
<main>
${ICON}
<h1>Countersign</h1>
<p>${text.intro}</p>
${download}
${csignSection(csign, origin, text)}
<h2>${text.installTitle}</h2>
<ol>
<li>${text.openFile}</li>
<li>${text.showQr}<pre>csign emparejar --url ${escapeHtml(origin)}</pre></li>
<li>${text.scan}</li>
</ol>
<p class="s">${text.update}</p>
<h2>${text.agentTitle}</h2>
<p>${text.agentIntro}</p>
<pre>npx skills add ${escapeHtml(new URL(origin).host)} -g</pre>
<p class="s">${text.agentNote}</p>
${verify}
</main>
</body>
</html>
`;
}
