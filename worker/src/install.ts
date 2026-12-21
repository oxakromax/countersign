import { installText } from "./install-text";
import { requestLanguage } from "./lang";
import {
  CSIGN_RELEASE_KEY,
  csignDownload,
  installScript,
  isCsignPath,
  parseCsignRelease,
} from "./csign";
import { landingPage } from "./landing";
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
    return new Response(
      head ? null : landingPage(installText(language), language, release, csign, publicOrigin(url)),
      { headers },
    );
  }

  if (bucket === undefined) return notFound(baseHeaders);
  if (url.pathname === INFO_PATH) {
    const release = await readManifest(bucket, RELEASE_KEY, parseRelease);
    if (release === null || release.versionCode === undefined) return notFound(baseHeaders);
    const headers = new Headers(baseHeaders);
    headers.set("content-type", "application/json");
    headers.set("cache-control", "public, max-age=300, no-transform");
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
