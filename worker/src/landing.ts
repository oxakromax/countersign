import type { InstallText, Language } from "./install-text";
import type { Release } from "./install";
import { CSIGN_TARGETS, csignFileName, type CsignRelease } from "./csign";

const REPO = "https://github.com/oxakromax/countersign";
export const LINKS = {
  repo: REPO,
  readme: `${REPO}#readme`,
  threats: `${REPO}/blob/main/docs/AMENAZAS.md`,
  security: `${REPO}/blob/main/SECURITY.md`,
  license: `${REPO}/blob/main/LICENSE`,
  relay: `${REPO}/blob/main/worker/README.md`,
  author: "https://github.com/oxakromax",
} as const;

export function escapeHtml(text: string): string {
  return text
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

export const esc = escapeHtml;

export function groupHex(hex: string): string {
  return (hex.match(/.{1,8}/g) ?? []).join(" ");
}

export function fill(s: string): string {
  return s.replace(/\{(\w+)\}/g, (_, key: string) => LINKS[key as keyof typeof LINKS]);
}

// Icono de la app (el mismo `ICON` de install.ts, con tamaño variable).
export const icon = (px: number): string =>
  `<svg viewBox="0 0 108 108" width="${px}" height="${px}" aria-hidden="true"><rect width="108" height="108" rx="24" fill="#27407A"/><g fill="none" stroke="#fff" stroke-linecap="round" stroke-linejoin="round"><path d="M75.96,44.32 A24,24 0 1 1 66.07,33.26" stroke-width="5"/><path d="M40,55 L50,65 L76,33" stroke-width="7.5"/></g></svg>`;

export const FAVICON =
  "data:image/svg+xml," +
  encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 108 108"><rect width="108" height="108" rx="24" fill="#27407A"/><g fill="none" stroke="#fff" stroke-linecap="round" stroke-linejoin="round"><path d="M75.96,44.32 A24,24 0 1 1 66.07,33.26" stroke-width="5"/><path d="M40,55 L50,65 L76,33" stroke-width="7.5"/></g></svg>',
  );

// Símbolos reutilizados con <use href="#…"> (mismo documento: no lo bloquea la CSP).
export const SYMBOLS = `<svg class="sym" aria-hidden="true"><defs>
<symbol id="i-dl" viewBox="0 0 24 24"><path d="M12 4v11m-5-5 5 5 5-5M5 20h14"/></symbol>
<symbol id="i-term" viewBox="0 0 24 24"><rect x="3" y="4.5" width="18" height="15" rx="3"/><path d="m7.5 10 2.5 2.5-2.5 2.5M12.5 15h4"/></symbol>
<symbol id="i-fp" viewBox="0 0 24 24"><path d="M6.6 19.6c1.2-2 1.9-4.2 1.9-6.6a3.5 3.5 0 0 1 7 0c0 1.5-.1 3-.4 4.4M12 13c0 3.2-.8 6-2.3 8.4M4.3 16.4C4.8 15.4 5 14.2 5 13a7 7 0 0 1 12.2-4.7M18.8 11.5c.1.5.2 1 .2 1.5 0 2-.2 3.9-.7 5.6M3.8 9.5A8.8 8.8 0 0 1 15.9 4.9"/></symbol>
<symbol id="i-mark" viewBox="27 27 54 54"><path d="M75.96,44.32 A24,24 0 1 1 66.07,33.26" stroke-width="5"/><path d="M40,55 L50,65 L76,33" stroke-width="7.5"/></symbol>
<symbol id="i-key" viewBox="0 0 24 24"><circle cx="8" cy="15.5" r="4.5"/><path d="m11.3 12.2 8.2-8.2m-3 3 2.5 2.5M14 9.5l2 2"/></symbol>
<symbol id="i-relay" viewBox="0 0 24 24"><rect x="3" y="5.5" width="18" height="13" rx="3"/><path d="M7.5 12h.01m3 0h.01m3 0h.01m3 0h.01" stroke-width="2.6"/></symbol>
<symbol id="i-code" viewBox="0 0 24 24"><path d="m8 7-5 5 5 5m8-10 5 5-5 5M14 4l-4 16"/></symbol>
</defs></svg>`;

export const use = (id: string, cls = ""): string =>
  `<svg${cls ? ` class="${cls}"` : ""} aria-hidden="true"><use href="#${id}"/></svg>`;

export const STYLE = `
:root{color-scheme:light dark;--bg:#f7f7f5;--sf:#fff;--tn:#eceff5;--tx:#1b1d22;--sc:#565a64;--ln:#d6d7d3;--pr:#27407a;--ph:#1c2f5c;--op:#fff;--wa:#5c3d00;--wb:#fdeecb;--tb:#151a26;--tt:#e7eaf1;--td:#a6aec0;--tp:#b3c5f5;--ts:#f0cf8e;--sh:0 1px 2px rgb(21 26 38/.06),0 14px 36px -10px rgb(21 26 38/.22);--mo:ui-monospace,"SF Mono","Cascadia Mono","JetBrains Mono",Menlo,Consolas,monospace}
@media (prefers-color-scheme:dark){:root{--bg:#121317;--sf:#1b1d23;--tn:#191d27;--tx:#eceef2;--sc:#a9adb8;--ln:#33363f;--pr:#b3c5f5;--ph:#d3defb;--op:#13234d;--wa:#ffdf9a;--wb:#3a2c0b;--tb:#1a1e2a;--sh:0 0 0 1px #2c2f38,0 14px 36px -10px rgb(0 0 0/.6)}}
*{box-sizing:border-box}
html{-webkit-text-size-adjust:100%;scroll-behavior:smooth}
body{margin:0;background:var(--bg);color:var(--tx);font:1rem/1.6 system-ui,-apple-system,"Segoe UI",Roboto,"Noto Sans",sans-serif}
a{color:var(--pr);text-underline-offset:.2em}
a:hover{text-decoration-thickness:2px}
:focus-visible{outline:3px solid var(--pr);outline-offset:3px;border-radius:4px}
code,pre{font-family:var(--mo)}
p code{font-size:.875em;padding:.1em .35em;border-radius:.35em;border:1px solid var(--ln);white-space:nowrap}
h1,h2,h3,h4{text-wrap:balance}
.sym{position:absolute;width:0;height:0;overflow:hidden}
.w{max-width:76rem;margin:0 auto;padding:0 clamp(1.25rem,4vw,2.5rem)}
.skip{position:absolute;left:1rem;top:-5rem;z-index:9;padding:.75rem 1rem;border-radius:.5rem;background:var(--tx);color:var(--bg)}
.skip:focus{top:.75rem}
.top .w{display:flex;align-items:center;justify-content:space-between;gap:1rem;min-height:4.5rem}
.brand{display:flex;align-items:center;gap:.625rem;min-height:44px;font-weight:700;font-size:1.0625rem;letter-spacing:-.01em;color:var(--tx);text-decoration:none}
.nav{display:flex;align-items:center;gap:1.75rem}
.lk{display:none;gap:1.5rem;font-size:.9375rem}
.lk a{color:var(--sc);text-decoration:none}
.lk a:hover{color:var(--tx)}
@media (min-width:52rem){.lk{display:flex}}
.lang{display:flex;padding:3px;border:1px solid var(--ln);border-radius:999px;background:var(--sf)}
.lang a{display:grid;place-items:center;min-width:44px;min-height:38px;border-radius:999px;font-size:.8125rem;font-weight:650;letter-spacing:.03em;color:var(--sc);text-decoration:none}
.lang a:hover{color:var(--tx)}
.lang a[aria-current]{background:var(--tx);color:var(--bg)}
.hero{padding:clamp(1.5rem,5vw,4.5rem) 0 clamp(3.5rem,8vw,6.5rem)}
.hero .w{display:grid;gap:clamp(3rem,6vw,4.5rem);align-items:center}
@media (min-width:62rem){.hero .w{grid-template-columns:minmax(0,1fr) minmax(0,29rem)}}
.badge{display:inline-flex;align-items:center;gap:.5rem;padding:.25rem .75rem;border:1px solid var(--ln);border-radius:999px;background:var(--sf);font-size:.8125rem;font-weight:600;color:var(--sc)}
.badge::before{content:"";width:.5rem;height:.5rem;border-radius:50%;background:var(--pr)}
h1{margin:1.25rem 0;font-size:clamp(2.5rem,1.45rem + 4.2vw,4.25rem);line-height:1.03;letter-spacing:-.035em;font-weight:800}
h1 span{color:var(--pr)}
.lead{margin:0;max-width:35rem;font-size:clamp(1.0625rem,1rem + .35vw,1.25rem);color:var(--sc)}
.cta{display:flex;flex-wrap:wrap;gap:.75rem;margin:2rem 0 1rem}
.btn{display:inline-flex;align-items:center;justify-content:center;gap:.625rem;min-height:3.25rem;padding:.75rem 1.5rem;border-radius:999px;font-weight:650;text-decoration:none}
.btn svg{width:1.25rem;height:1.25rem;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.bp{background:var(--pr);color:var(--op)}
.bp:hover{background:var(--ph)}
.bp:focus-visible{outline-color:var(--tx)}
.bs{border:1.5px solid var(--ln);background:var(--sf);color:var(--tx)}
.bs:hover{border-color:var(--tx)}
@media (max-width:30rem){.cta .btn{flex:1 1 100%}}
.meta{margin:0;font-size:.875rem;color:var(--sc)}
.none{margin:2rem 0 1rem;padding:1rem 1.25rem;border:1.5px dashed var(--ln);border-radius:1rem;color:var(--sc)}
.scene{position:relative;width:100%;max-width:30rem;margin:0;justify-self:center}
.term{overflow:hidden;border-radius:1rem;background:var(--tb);color:var(--tt);box-shadow:var(--sh);font:.8125rem/1.65 var(--mo)}
.tbar{display:flex;justify-content:space-between;padding:.625rem 1.125rem;border-bottom:1px solid rgb(255 255 255/.09);font-size:.75rem;color:var(--td)}
.term pre{margin:0;padding:1rem 1.125rem 3rem;font:inherit;white-space:pre-wrap;overflow-wrap:anywhere}
.k .p,.k .ok{color:var(--tp)}
.k .f,.k .d{color:var(--td)}
.k .f,.nw{white-space:nowrap}
.k .s{color:var(--ts)}
.k .ok svg{width:1.05em;height:1.05em;vertical-align:-.15em;fill:none;stroke:currentColor;stroke-linecap:round;stroke-linejoin:round}
.duo{display:flex;align-items:flex-start;gap:.75rem}
.relay{flex:1;min-width:0;margin-left:1.5rem;padding:1.5rem 0 0 1rem;border-left:2px dashed var(--ln);font-size:.8125rem;line-height:1.4;color:var(--sc)}
.relay svg{display:block;width:1.375rem;height:1.375rem;margin-bottom:.375rem;fill:none;stroke:var(--pr);stroke-width:1.75;stroke-linecap:round;stroke-linejoin:round}
.relay b{display:block;color:var(--tx);font-weight:650;text-wrap:balance}
.rs{display:block}
.res{margin-top:.75rem}
.res pre{padding:.875rem 1.125rem}
.cy{margin-top:.5rem;font:.75rem/1.5 var(--mo);letter-spacing:.04em;overflow-wrap:anywhere}
.ph{position:relative;flex:none;width:14.5rem;margin:-2.75rem .25rem 0 0;padding:.875rem 1rem 1.125rem;border:1px solid var(--ln);border-radius:1.75rem;background:var(--sf);box-shadow:var(--sh);font-size:.8125rem;line-height:1.4}
.ph::before{content:"";display:block;width:3.5rem;height:.3rem;margin:0 auto .875rem;border-radius:9px;background:var(--ln)}
.pt{display:flex;align-items:center;gap:.4rem;font-size:.75rem;font-weight:650;color:var(--sc)}
.pt span{margin-left:auto;font-family:var(--mo);font-weight:500}
.ph p{margin:0}
.ph .who{margin-top:.875rem;font-size:.75rem;color:var(--sc)}
.ph .why{font-size:1.0625rem;font-weight:700;line-height:1.25}
.ph .nt{margin:.25rem 0 .75rem;font-size:.75rem;color:var(--sc)}
.kv{display:grid;padding:.5rem 0;border-top:1px solid var(--ln)}
.kv span{font-size:.75rem;color:var(--sc)}
.kv code{font-size:.8125rem;font-weight:600}
.bt{display:grid;grid-template-columns:1fr 1fr;gap:.5rem;margin-top:.625rem}
.bt span{display:flex;align-items:center;justify-content:center;gap:.3rem;min-height:2.5rem;border-radius:999px;font-weight:650}
.bt svg{width:1.125rem;height:1.125rem;fill:none;stroke:currentColor;stroke-width:1.75;stroke-linecap:round}
.no{border:1.5px solid var(--ln)}
.yes{background:var(--pr);color:var(--op)}
@media (max-width:30rem){.duo{flex-direction:column;gap:0}.relay{margin-left:1.5rem;padding:1rem 0 1rem 1rem}.relay svg{display:inline-block;vertical-align:-.35em;margin:0 .375rem 0 0}.relay b{display:inline}.cy{display:none}.ph{align-self:center;width:min(100%,16rem);margin:0}}
@keyframes up{from{opacity:0;transform:translateY(.75rem)}}
@keyframes fa{from{opacity:0}}
@keyframes dr{from{stroke-dashoffset:90}}
.ph{animation:up .6s .6s both cubic-bezier(.2,.7,.2,1)}
.l2{animation:fa .4s .3s both}
.res{animation:up .5s 1.7s both cubic-bezier(.2,.7,.2,1)}
.res .ok path{stroke-dasharray:90;animation:dr .6s 2s both ease-out}
@media (prefers-reduced-motion:reduce){html{scroll-behavior:auto}*,*::before{animation:none!important;transition:none!important}}
section{padding:clamp(3.5rem,8vw,6.5rem) 0}
.band{background:var(--tn)}
.hd{max-width:40rem;margin-bottom:clamp(2rem,4vw,3rem)}
h2{margin:0 0 .75rem;font-size:clamp(1.75rem,1.3rem + 1.8vw,2.5rem);line-height:1.12;letter-spacing:-.025em;font-weight:780}
.sub{margin:0;font-size:1.0625rem;color:var(--sc)}
h3{margin:0 0 .375rem;font-size:1.125rem;line-height:1.3;letter-spacing:-.01em}
.grid{display:grid;gap:1rem;margin:0;padding:0;list-style:none}
@media (min-width:52rem){.g3{grid-template-columns:repeat(3,1fr);gap:1.25rem}.g2{grid-template-columns:1fr 1fr;gap:1.25rem}}
.card{position:relative;padding:1.5rem;border:1px solid var(--ln);border-radius:1.25rem;background:var(--sf)}
.card p{margin:0;color:var(--sc)}
.ic{display:grid;place-items:center;width:3rem;height:3rem;margin-bottom:1.25rem;border-radius:.875rem;background:var(--tn);color:var(--pr)}
.band .ic{background:var(--bg)}
.ic svg{width:1.5rem;height:1.5rem;fill:none;stroke:currentColor;stroke-width:1.75;stroke-linecap:round;stroke-linejoin:round}
.g3{counter-reset:n}
.g3 .card{counter-increment:n}
.g3 h3::before{content:"0" counter(n);display:block;margin-bottom:.25rem;font:600 .8125rem var(--mo);color:var(--sc)}
.art{display:flex;align-items:center;height:7rem;margin:0 0 1.25rem;padding:.75rem;border-radius:.875rem;background:var(--tn)}
.art .bt{width:100%;margin:0;font-size:.875rem}
.art .no{background:var(--sf)}
.mini{display:block;width:100%;box-shadow:0 0 0 1px rgb(255 255 255/.08);padding:.75rem .875rem;border-radius:.625rem;background:var(--tb);color:var(--tt);font:.8125rem/1.6 var(--mo);white-space:pre-wrap;overflow-wrap:break-word;text-wrap:pretty}
.sx{display:grid;gap:2.5rem}
@media (min-width:62rem){.sx{grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:4rem;align-items:start}.srv{position:sticky;top:2rem}}
.srv{margin:0;overflow:hidden;border-radius:1rem;background:var(--tb);color:var(--tt);box-shadow:var(--sh)}
.srv dl{display:grid;grid-template-columns:auto minmax(0,1fr);gap:.625rem 1.25rem;margin:0;padding:1.125rem;font:.875rem/1.6 var(--mo)}
.srv dt{margin:0;color:var(--td);font-size:inherit}
.srv dd{margin:0;overflow-wrap:anywhere}
.srv figcaption{padding:1rem 1.125rem;border-top:1px solid rgb(255 255 255/.09);font-size:.9375rem;line-height:1.5;color:var(--tt)}
.pts{display:grid;gap:1.75rem;margin:0;padding:0;list-style:none}
.pts li{display:grid;grid-template-columns:2.75rem minmax(0,1fr);gap:1rem}
.pts .ic{width:2.75rem;height:2.75rem;margin:0}
.pts p{margin:0;color:var(--sc)}
.lim{margin-top:clamp(2.5rem,5vw,3.5rem);padding:1.5rem;border:1px solid var(--ln);border-radius:1.25rem;background:var(--sf)}
.lim ul{display:grid;gap:.5rem;margin:.75rem 0 1rem;padding-left:1.25rem;color:var(--sc)}
@media (min-width:52rem){.lim ul{grid-template-columns:repeat(3,1fr);gap:2rem}}
@media (min-width:62rem){.split .w{display:grid;grid-template-columns:17rem minmax(0,1fr);gap:4rem}.split .hd{position:sticky;top:2rem;align-self:start}}
.steps{margin:0;padding:0;list-style:none;counter-reset:s}
.steps>li{position:relative;padding:0 0 3rem 3.75rem}
.steps>li:last-child{padding-bottom:0}
.steps>li::before{counter-increment:s;content:counter(s);position:absolute;left:0;top:-.125rem;display:grid;place-items:center;width:2.5rem;height:2.5rem;border-radius:50%;background:var(--pr);color:var(--op);font-weight:700}
.steps>li:not(:last-child)::after{content:"";position:absolute;left:1.25rem;top:3rem;bottom:.75rem;border-left:2px solid var(--ln)}
.steps h3{margin-top:.25rem;font-size:1.25rem}
.steps p{max-width:42rem;margin:.5rem 0;color:var(--sc)}
.steps .btn{margin:.75rem 0 .5rem}
.cmd{position:relative;display:block;margin:.625rem 0;padding:.875rem 1rem .875rem 2.25rem;border-radius:.75rem;background:var(--tb);color:var(--tt);font:.875rem/1.6 var(--mo);white-space:pre-wrap;overflow-wrap:break-word;-webkit-user-select:all;user-select:all;cursor:text}
@media (max-width:40rem){.steps>li{padding-left:0}.steps>li::after{display:none}.steps>li::before{width:2.25rem;height:2.25rem;top:-.05rem}.steps h3{padding-left:3rem;min-height:2.25rem}}
.cmd::before{content:"$";position:absolute;left:1rem;color:var(--tp)}
.cmd.ps::before{content:">"}
.hint{font-size:.8125rem}
.plat{margin:1.25rem 0 0}
.plat h4{display:flex;align-items:center;gap:.5rem;margin:0;font-size:1rem}
.plat p{margin:0;font-size:.875rem}
.tag{padding:.0625rem .5rem;border-radius:999px;background:var(--wb);color:var(--wa);font-size:.75rem;font-weight:650}
.steps .note{margin-top:1rem;padding-left:.875rem;border-left:3px solid var(--ln);font-size:.875rem}
.chips{display:flex;flex-wrap:wrap;gap:.5rem;margin:.75rem 0;padding:0;list-style:none}
.chips li{padding:.25rem .75rem;border:1px solid var(--ln);border-radius:999px;background:var(--sf);font-size:.875rem}
.chips li:last-child{border-style:dashed;color:var(--sc)}
details{margin:.75rem 0 0;border:1px solid var(--ln);border-radius:1rem;background:var(--sf)}
summary{display:flex;align-items:center;justify-content:space-between;gap:1rem;min-height:3.25rem;padding:.75rem 1.25rem;font-weight:650;cursor:pointer;list-style:none;border-radius:1rem}
summary::-webkit-details-marker{display:none}
summary::after{content:"+";font:400 1.5rem/1 var(--mo);color:var(--sc)}
details[open] summary::after{content:"−"}
summary:focus-visible{outline-offset:-3px}
dl{margin:0;padding:0 1.25rem 1.25rem}
dt{margin-top:.75rem;font-size:.875rem;color:var(--sc)}
dt a{display:inline-block;padding:.25rem 0}
dd{margin:.25rem 0 0}
.hash{display:block;padding:.625rem .875rem;border-radius:.625rem;background:var(--tn);font:.875rem/1.7 var(--mo);word-spacing:.15em;overflow-wrap:anywhere;-webkit-user-select:all;user-select:all}
#verificar .note{max-width:42rem;margin:0 0 1rem;color:var(--sc)}
footer{padding:3rem 0;border-top:1px solid var(--ln);font-size:.9375rem;color:var(--sc)}
footer .w{display:grid;gap:1.5rem}
@media (min-width:52rem){footer .w{grid-template-columns:1fr 1fr;align-items:start}footer ul{justify-content:flex-end}}
footer p{margin:.5rem 0 0}
footer ul{display:flex;flex-wrap:wrap;gap:.25rem 1.5rem;margin:0;padding:0;list-style:none}
footer ul a{display:inline-block;padding:.5rem 0;color:var(--sc)}
footer ul a:hover{color:var(--tx)}
`;

export const LANGS: readonly (readonly [Language, string, string])[] = [
  ["es", "ES", "Español"],
  ["en", "EN", "English"],
  ["pt", "PT", "Português"],
];

/**
 * release: { version, size, sha256, certSha256 } | null
 * csign:   { version, files: { [target]: { sha256 } } } | null
 */
export function landingPage(
  text: InstallText,
  language: Language,
  release: Release | null,
  csign: CsignRelease | null,
  origin: string,
): string {
  const host = new URL(origin).host;
  const o = esc(origin);
  const ow = `${o}<wbr>`; // corte de línea preferido antes de la ruta, en pantallas angostas
  const langSwitch = LANGS.map(
    ([code, label, name]) =>
      `<a href="?lang=${code}" hreflang="${code}" lang="${code}" title="${name}"${code === language ? ' aria-current="true"' : ""}>${label}</a>`,
  ).join("");

  const pcBtn = `<a class="btn bs" href="#pc">${use("i-term")}${text.ctaPc}</a>`;
  const heroCta =
    release === null
      ? `<p class="none">${text.noRelease} ${fill(text.buildFromSource)}</p>${csign === null ? "" : `<div class="cta">${pcBtn}</div>`}`
      : `<div class="cta"><a class="btn bp" href="/countersign.apk">${use("i-dl")}${text.download}</a>${pcBtn}</div>
<p class="meta">${text.version(esc(release.version), Math.round(release.size / 1e6))}</p>`;

  const appStep =
    release === null
      ? `<p>${text.noRelease}</p>`
      : `<a class="btn bp" href="/countersign.apk">${use("i-dl")}${text.download}</a>
<p class="meta">${text.version(esc(release.version), Math.round(release.size / 1e6))}</p>
<p>${text.openFile}</p>
<p>${text.update} <a href="#verificar">${text.verifyLink}</a></p>`;

  const csignStep =
    csign === null
      ? `<p>${text.csignMissing} ${fill(text.buildFromSource)}</p>`
      : `<p>${text.csignIntro}</p>
<div class="plat"><h4>Linux</h4><p>${text.csignLinux}</p></div>
<code class="cmd">curl <span class="nw">-fsSL</span> ${ow}/install.sh | sh</code>
<div class="plat"><h4>Windows <span class="tag">${text.csignExperimental}</span></h4><p>${text.csignWindows}</p></div>
<code class="cmd ps">irm ${ow}/install.ps1 | iex</code>
<p class="hint">${text.selectHint}</p>
<p class="note">${text.csignNote} <a href="#verificar">${text.csignManualLink}</a></p>`;

  const apkHashes =
    release === null
      ? ""
      : `<details><summary>${text.verifyApk(esc(release.version))}</summary><dl>
<dt>${text.fileHash}</dt><dd><code class="hash">${groupHex(release.sha256)}</code></dd>
<dt>${text.certHash}</dt><dd><code class="hash">${groupHex(release.certSha256)}</code></dd>
</dl></details>`;
  const csignHashes =
    csign === null
      ? ""
      : `<details><summary>${text.csignManual(esc(csign.version))}</summary><dl>
${CSIGN_TARGETS.map((x) => `<dt><a href="/${csignFileName(x)}">${csignFileName(x)}</a></dt><dd><code class="hash">${groupHex(csign.files[x].sha256)}</code></dd>`).join("\n")}
</dl></details>`;
  const verify =
    release === null && csign === null
      ? ""
      : `<section id="verificar" class="split" aria-labelledby="h-ver"><div class="w">
<div class="hd"><h2 id="h-ver">${text.verifyTitle}</h2><p class="sub">${text.verifyIntro}</p></div>
<div><p class="note">${fill(text.verifyRepo)}</p>
${apkHashes}
${csignHashes}
</div></div></section>`;

  return `<!doctype html>
<html lang="${language}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex">
<meta name="description" content="${esc(text.description)}">
<meta name="theme-color" content="#f7f7f5" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#121317" media="(prefers-color-scheme: dark)">
<title>${esc(text.title)}</title>
<link rel="icon" href="${FAVICON}">
${LANGS.map(([c]) => `<link rel="alternate" hreflang="${c}" href="${o}/?lang=${c}">`).join("\n")}
<style>${STYLE}</style>
</head>
<body>
${SYMBOLS}
<a class="skip" href="#main">${text.skip}</a>
<header class="top"><div class="w">
<a class="brand" href="/">${icon(32)}Countersign</a>
<div class="nav">
<nav class="lk" aria-label="Countersign"><a href="#como">${text.navHow}</a><a href="#seguridad">${text.navSecurity}</a><a href="#instalar">${text.navInstall}</a></nav>
<nav class="lang" aria-label="${text.langLabel}">${langSwitch}</nav>
</div></div></header>
<main id="main">
<section class="hero" aria-labelledby="h-hero"><div class="w">
<div>
<span class="badge">${text.heroBadge}</span>
<h1 id="h-hero">${text.heroTitle}</h1>
<p class="lead">${text.intro}</p>
${heroCta}
</div>
<figure class="scene" role="img" aria-label="${esc(text.figLabel)}">
<div class="term k" aria-hidden="true"><div class="tbar"><span>~/demo</span><span>bash</span></div>
<pre><span class="p">$</span> csign pedir <span class="f">--motivo</span> <span class="s">"${text.termMotive}"</span> <span class="f">--env</span> NPM_TOKEN <span class="f">--</span> npm publish
<span class="d l2">${text.termWaiting}</span></pre></div>
<div class="duo" aria-hidden="true">
<div class="relay">${use("i-key")}<b>${text.relayLabel}</b><span class="rs">${text.relaySub}</span><div class="cy">9f3a c07e 51d2 b8e4…</div></div>
<div class="ph"><div class="pt">${icon(16)}Countersign<span>4:32</span></div>
<p class="who">Claude · oxa-pc</p>
<p class="why">${text.termMotive}</p>
<p class="nt">${text.phoneNote}</p>
<div class="kv"><span>${text.phoneAsks}</span><code>NPM_TOKEN</code></div>
<div class="kv"><span>${text.phoneRun}</span><code><b>npm</b> publish</code></div>
<div class="bt"><span class="no">${text.phoneReject}</span><span class="yes">${use("i-fp")}${text.phoneApprove}</span></div>
</div></div>
<div class="term k res" aria-hidden="true"><pre><span class="ok"><svg viewBox="0 0 24 24"><path d="m5 12.5 4.5 4.5L19 7" stroke-width="2.4"/></svg> ${text.termApproved}</span>
+ demo@1.2.0</pre></div>
</figure>
</div></section>

<section id="como" aria-labelledby="h-como"><div class="w">
<div class="hd"><h2 id="h-como">${text.howTitle}</h2><p class="sub">${text.howIntro}</p></div>
<ol class="grid g3">
<li class="card"><div class="art"><code class="mini k"><span class="p">$</span> csign pedir <span class="f">--env</span> NPM_TOKEN <span class="f">--</span> npm publish</code></div><h3>${text.how1Title}</h3><p>${text.how1Body}</p></li>
<li class="card"><div class="art" aria-hidden="true"><div class="bt"><span class="no">${text.phoneReject}</span><span class="yes">${use("i-fp")}${text.phoneApprove}</span></div></div><h3>${text.how2Title}</h3><p>${text.how2Body}</p></li>
<li class="card"><div class="art"><code class="mini k"><span class="ok">✓ NPM_TOKEN → npm publish</span>
<span class="d"># ${text.how3Art}</span></code></div><h3>${text.how3Title}</h3><p>${text.how3Body}</p></li>
</ol></div></section>

<section id="seguridad" class="band" aria-labelledby="h-seg"><div class="w">
<div class="hd"><h2 id="h-seg">${text.secTitle}</h2><p class="sub">${text.secIntro}</p></div>
<div class="sx">
<figure class="srv k"><div class="tbar" aria-hidden="true"><span>${text.srvTitle}</span><span>${esc(host)}</span></div>
<dl aria-hidden="true"><dt>${text.srvMailbox}</dt><dd>7c1e04b9 d2a8…</dd><dt>${text.srvData}</dt><dd>9f3ac07e 51d2b8e4 0a6f3d77 e21b88c5 1f0d6a94 c3e25b70…</dd><dt>${text.srvExpires}</dt><dd>4:59</dd></dl>
<figcaption>${text.srvNote}</figcaption></figure>
<ul class="pts">
<li><div class="ic">${use("i-key")}</div><div><h3>${text.sec1Title}</h3><p>${text.sec1Body}</p></div></li>
<li><div class="ic">${use("i-relay")}</div><div><h3>${text.sec2Title}</h3><p>${fill(text.sec2Body)}</p></div></li>
<li><div class="ic">${use("i-fp")}</div><div><h3>${text.sec3Title}</h3><p>${text.sec3Body}</p></div></li>
<li><div class="ic">${use("i-code")}</div><div><h3>${text.sec4Title}</h3><p>${text.sec4Body}</p></div></li>
</ul></div>
<div class="lim"><h3>${text.limTitle}</h3><ul><li>${text.lim1}</li><li>${text.lim2}</li><li>${text.lim3}</li></ul><a href="${LINKS.threats}">${text.secLimitsLink}</a></div>
</div></section>

<section id="instalar" class="split" aria-labelledby="h-ins"><div class="w">
<div class="hd"><h2 id="h-ins">${csign === null ? text.installTitleShort : text.installTitle}</h2><p class="sub">${csign === null ? text.installPending : text.installIntro}</p></div>
<ol class="steps">
<li><h3>${text.appTitle}</h3>
${appStep}</li>
<li id="pc"><h3>${text.csignTitle}</h3>
${csignStep}</li>
${csign === null ? "" : `<li><h3>${text.pairTitle}</h3>
<p>${text.showQr}</p>
<code class="cmd">csign emparejar <span class="nw">--url</span> ${o}</code>
<p>${text.scan}</p>
<p class="meta">${text.pairNote}</p></li>
<li><h3>${text.agentTitle}</h3>
<p>${text.agentIntro}</p>
<ul class="chips"><li>Claude Code</li><li>Codex</li><li>Cursor</li><li>Gemini CLI</li><li>Antigravity</li><li>OpenCode</li><li>${text.agentsOthers}</li></ul>
<code class="cmd">npx skills add ${esc(host)} <span class="nw">-g</span></code>
<p class="meta">${text.agentNote}</p></li>`}
</ol></div></section>
${verify}
</main>
<footer><div class="w">
<div><a class="brand" href="/">${icon(24)}Countersign</a><p>${text.footerTagline}</p><p>Beta · ${text.footerBy} <a href="${LINKS.author}">oxakromax</a></p></div>
<ul>
<li><a href="${LINKS.repo}">${text.footerSource}</a></li>
<li><a href="${LINKS.license}">${text.footerLicense}</a></li>
<li><a href="${LINKS.security}">${text.footerSecurity}</a></li>
<li><a href="${LINKS.threats}">${text.footerThreats}</a></li>
<li><a href="${LINKS.relay}">${text.footerRelay}</a></li>
</ul>
</div></footer>
</body>
</html>
`;
}
