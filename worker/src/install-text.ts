/** Textos de la página de instalación, en los mismos idiomas que la app. */
export interface InstallText {
  title: string;
  intro: string;
  noRelease: string;
  download: string;
  version: (version: string, megabytes: number) => string;
  csignTitle: string;
  csignIntro: string;
  csignLinux: string;
  csignWindows: string;
  csignNote: string;
  csignManual: (version: string) => string;
  installTitle: string;
  openFile: string;
  showQr: string;
  scan: string;
  update: string;
  agentTitle: string;
  agentIntro: string;
  agentNote: string;
  verifyTitle: string;
  fileHash: string;
  certHash: string;
}

const es: InstallText = {
  title: "Countersign para Android",
  intro:
    "Tu agente pide un secreto o una aprobación desde el PC. Tú respondes en el celular con tu huella.",
  noRelease: "Todavía no hay una versión publicada.",
  download: "Descargar para Android",
  version: (version, megabytes) =>
    `Versión ${version}, ${megabytes} MB. Android 12 o superior, 64 bits (arm64).`,
  csignTitle: "Instalar en el PC",
  csignIntro:
    "Tu agente usa el comando <code>csign</code>. El instalador comprueba la descarga, lo deja en tu carpeta de usuario y no pide permisos de administrador.",
  csignLinux: "En Linux, en una terminal:",
  csignWindows: "En Windows, en PowerShell:",
  csignNote:
    "En Windows está en prueba y el programa no tiene firma de editor, así que Windows puede mostrar una advertencia. Aprobar desde el PC y recordar credenciales en él solo funciona en Linux.",
  csignManual: (version) => `Descargar a mano la versión ${version}`,
  installTitle: "Instalar y emparejar",
  openFile:
    "Abre el archivo descargado. Si Android lo pide, permite instalar apps desde tu navegador.",
  showQr: "En el PC, abre Countersign y toca «Mostrar código QR», o ejecuta en una terminal:",
  scan: "En la app, escanea el código QR y escribe en el PC los 6 dígitos que muestra el celular.",
  update:
    "Si ya la tienes instalada, se actualiza encima y conserva el emparejamiento y tus credenciales.",
  agentTitle: "Enseñarle a tu agente",
  agentIntro:
    "Instala la skill en Claude Code, Codex, Cursor, Gemini CLI, Antigravity, OpenCode y otros:",
  agentNote: "Necesita Node.js. El instalador te pregunta en qué agentes ponerla.",
  verifyTitle: "Comprobar la descarga",
  fileHash: "SHA-256 del archivo:",
  certHash: "SHA-256 del certificado de firma:",
};

const en: InstallText = {
  title: "Countersign for Android",
  intro:
    "Your agent asks for a secret or an approval from your PC. You answer on your phone with your fingerprint.",
  noRelease: "No version has been published yet.",
  download: "Download for Android",
  version: (version, megabytes) =>
    `Version ${version}, ${megabytes} MB. Android 12 or later, 64-bit (arm64).`,
  csignTitle: "Install on your PC",
  csignIntro:
    "Your agent uses the <code>csign</code> command. The installer checks the download, puts it in your user folder and does not ask for administrator rights.",
  csignLinux: "On Linux, in a terminal:",
  csignWindows: "On Windows, in PowerShell:",
  csignNote:
    "Windows support is experimental and the program has no publisher signature, so Windows may show a warning. Approving on the PC and remembering credentials there only work on Linux.",
  csignManual: (version) => `Download version ${version} manually`,
  installTitle: "Install and pair",
  openFile: "Open the downloaded file. If Android asks, allow your browser to install apps.",
  showQr: "On your PC, open Countersign and tap “Show QR code”, or run this in a terminal:",
  scan: "In the app, scan the QR code, then type on your PC the 6 digits shown on your phone.",
  update:
    "If you already have it, this updates it in place and keeps your pairing and your credentials.",
  agentTitle: "Teach your agent",
  agentIntro:
    "Install the skill in Claude Code, Codex, Cursor, Gemini CLI, Antigravity, OpenCode and others:",
  agentNote: "Requires Node.js. The installer asks which agents to add it to.",
  verifyTitle: "Verify the download",
  fileHash: "SHA-256 of the file:",
  certHash: "SHA-256 of the signing certificate:",
};

const pt: InstallText = {
  title: "Countersign para Android",
  intro:
    "Seu agente pede um segredo ou uma aprovação no PC. Você responde no celular com a sua digital.",
  noRelease: "Ainda não há uma versão publicada.",
  download: "Baixar para Android",
  version: (version, megabytes) =>
    `Versão ${version}, ${megabytes} MB. Android 12 ou superior, 64 bits (arm64).`,
  csignTitle: "Instalar no PC",
  csignIntro:
    "Seu agente usa o comando <code>csign</code>. O instalador verifica o download, coloca o programa na sua pasta de usuário e não pede permissão de administrador.",
  csignLinux: "No Linux, em um terminal:",
  csignWindows: "No Windows, no PowerShell:",
  csignNote:
    "O suporte ao Windows é experimental e o programa não tem assinatura de editor, então o Windows pode mostrar um aviso. Aprovar no PC e lembrar credenciais nele só funciona no Linux.",
  csignManual: (version) => `Baixar manualmente a versão ${version}`,
  installTitle: "Instalar e parear",
  openFile:
    "Abra o arquivo baixado. Se o Android pedir, permita instalar apps pelo seu navegador.",
  showQr: "No PC, abra o Countersign e toque em “Mostrar código QR”, ou execute em um terminal:",
  scan: "No app, escaneie o código QR e digite no PC os 6 dígitos que aparecem no celular.",
  update:
    "Se você já tem o app, ele é atualizado e mantém o pareamento e as suas credenciais.",
  agentTitle: "Ensinar seu agente",
  agentIntro:
    "Instale a skill no Claude Code, Codex, Cursor, Gemini CLI, Antigravity, OpenCode e outros:",
  agentNote: "Requer Node.js. O instalador pergunta em quais agentes instalar.",
  verifyTitle: "Verificar o download",
  fileHash: "SHA-256 do arquivo:",
  certHash: "SHA-256 do certificado de assinatura:",
};

const TEXTS = { es, en, pt };
export type Language = keyof typeof TEXTS;

/** Elige por `Accept-Language`, según el orden de preferencia; inglés si no hay otro. */
export function pickLanguage(header: string | null): Language {
  const wanted = (header ?? "")
    .slice(0, 256)
    .split(",")
    .map((part) => {
      const [tag = "", ...params] = part.trim().toLowerCase().split(";");
      const q = params.map((p) => /^\s*q=([0-9.]+)\s*$/.exec(p)?.[1]).find((v) => v !== undefined);
      return { language: tag.split("-")[0] ?? "", q: q === undefined ? 1 : Number(q) };
    })
    .filter(({ language, q }) => q > 0 && Object.hasOwn(TEXTS, language))
    .sort((a, b) => b.q - a.q);
  return (wanted[0]?.language as Language | undefined) ?? "en";
}

export function installText(language: Language): InstallText {
  return TEXTS[language];
}
