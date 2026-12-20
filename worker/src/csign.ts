import shellScript from "./install-scripts/install.sh";
import powershellScript from "./install-scripts/install.ps1";
import type { DownloadFile } from "./install";

/** Versión vigente de `csign`; solo la escribe `scripts/publicar-csign.sh`. */
export const CSIGN_RELEASE_KEY = "csign.json";

export const CSIGN_TARGETS = [
  "linux-amd64",
  "linux-arm64",
  "windows-amd64",
  "windows-arm64",
] as const;
export type CsignTarget = (typeof CSIGN_TARGETS)[number];

export interface CsignRelease {
  version: string;
  files: Record<CsignTarget, { key: string; size: number; sha256: string }>;
}

/** Nombre público de cada binario: `csign-linux-amd64`, `csign-windows-amd64.exe`. */
export function csignFileName(target: CsignTarget): string {
  return `csign-${target}${target.startsWith("windows") ? ".exe" : ""}`;
}

export const CSIGN_SCRIPTS: Record<string, string> = {
  "/install.sh": shellScript,
  "/install.ps1": powershellScript,
};

const FILES = new Map(CSIGN_TARGETS.map((target) => [`/${csignFileName(target)}`, target]));

export function isCsignPath(pathname: string): boolean {
  return FILES.has(pathname) || Object.hasOwn(CSIGN_SCRIPTS, pathname);
}

export function parseCsignRelease(value: unknown): CsignRelease | null {
  if (typeof value !== "object" || value === null) return null;
  const { version, files } = value as Record<string, unknown>;
  if (typeof version !== "string" || !/^[0-9]+(\.[0-9]+){2}$/.test(version)) return null;
  if (typeof files !== "object" || files === null) return null;
  const parsed: Partial<CsignRelease["files"]> = {};
  for (const target of CSIGN_TARGETS) {
    const file: unknown = (files as Record<string, unknown>)[target];
    if (typeof file !== "object" || file === null) return null;
    const { key, size, sha256 } = file as Record<string, unknown>;
    if (typeof key !== "string" || !/^csign-[0-9A-Za-z.-]{1,80}$/.test(key)) return null;
    if (typeof size !== "number" || !Number.isSafeInteger(size) || size <= 0) return null;
    if (typeof sha256 !== "string" || !/^[0-9a-f]{64}$/.test(sha256)) return null;
    parsed[target] = { key, size, sha256 };
  }
  return { version, files: parsed as CsignRelease["files"] };
}

export function csignDownload(pathname: string, release: CsignRelease): DownloadFile | null {
  const target = FILES.get(pathname);
  if (target === undefined) return null;
  const { key, size } = release.files[target];
  return { key, size, contentType: "application/octet-stream", filename: csignFileName(target) };
}

/** El instalador lleva la versión y las huellas, para no instalar una descarga dañada. */
export function installScript(pathname: string, release: CsignRelease, origin: string): string {
  let script = (CSIGN_SCRIPTS[pathname] ?? "")
    .replaceAll("__ORIGIN__", origin)
    .replaceAll("__VERSION__", release.version);
  for (const target of CSIGN_TARGETS) {
    const mark = `__SHA_${target.toUpperCase().replace("-", "_")}__`;
    script = script.replaceAll(mark, release.files[target].sha256);
  }
  return script;
}
