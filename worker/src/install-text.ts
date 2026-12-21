/** Textos de la página de instalación, en los mismos idiomas que la app. */
export interface InstallText {
  // Cabecera y héroe
  title: string;
  description: string;
  skip: string;
  navHow: string;
  navSecurity: string;
  navInstall: string;
  langLabel: string;
  heroBadge: string;
  heroTitle: string;
  intro: string;
  download: string;
  ctaPc: string;
  version: (version: string, megabytes: number) => string;
  noRelease: string;
  figLabel: string;
  termMotive: string;
  termWaiting: string;
  termApproved: string;
  relayLabel: string;
  relaySub: string;
  phoneNote: string;
  phoneAsks: string;
  phoneRun: string;
  phoneReject: string;
  phoneApprove: string;
  // Cómo funciona
  howTitle: string;
  howIntro: string;
  how1Title: string;
  how1Body: string;
  how2Title: string;
  how2Body: string;
  how3Title: string;
  how3Body: string;
  // Seguridad
  secTitle: string;
  secIntro: string;
  sec1Title: string;
  sec1Body: string;
  sec2Title: string;
  sec2Body: string;
  sec3Title: string;
  sec3Body: string;
  sec4Title: string;
  sec4Body: string;
  secLimitsLink: string;
  // Instalar
  installTitle: string;
  installIntro: string;
  appTitle: string;
  openFile: string;
  update: string;
  verifyLink: string;
  csignTitle: string;
  csignIntro: string;
  csignLinux: string;
  csignWindows: string;
  csignExperimental: string;
  csignNote: string;
  csignManualLink: string;
  csignMissing: string;
  selectHint: string;
  pairTitle: string;
  showQr: string;
  scan: string;
  pairNote: string;
  agentTitle: string;
  agentIntro: string;
  agentsOthers: string;
  agentNote: string;
  // Verificar
  verifyTitle: string;
  verifyIntro: string;
  verifyRepo: string;
  verifyApk: (version: string) => string;
  fileHash: string;
  certHash: string;
  csignManual: (version: string) => string;
  // Pie
  footerTagline: string;
  footerSource: string;
  footerLicense: string;
  footerSecurity: string;
  footerThreats: string;
  footerRelay: string;
  footerBy: string;
  // Cómo funciona (ilustración)
  how3Art: string;
  // Seguridad (panel y límites)
  srvTitle: string;
  srvMailbox: string;
  srvData: string;
  srvExpires: string;
  srvNote: string;
  limTitle: string;
  lim1: string;
  lim2: string;
  lim3: string;
  // Instalar (estado sin versión)
  buildFromSource: string;
  installTitleShort: string;
  installPending: string;
}

const es: InstallText = {
  title: "Countersign · Secretos y aprobaciones para tu agente, con tu huella",
  description: "Tu agente de IA te pide un secreto o una aprobación desde el PC y tú respondes en el celular con tu huella. Cifrado de extremo a extremo y de código abierto.",
  skip: "Saltar al contenido",
  navHow: "Cómo funciona",
  navSecurity: "Seguridad",
  navInstall: "Instalar",
  langLabel: "Idioma",
  heroBadge: "Beta · Código abierto",
  heroTitle: "Tu agente pide.<br><span>Tu huella responde.</span>",
  intro: "Cuando Claude Code, Codex o Cursor necesitan un token o tu permiso, te llega la solicitud al celular Android. Apruebas con tu huella y el secreto viaja cifrado directo al comando, nunca al chat.",
  download: "Descargar para Android",
  ctaPc: "Instalar csign en el PC",
  version: (version, megabytes) => `Versión ${version} · ${megabytes} MB · Android 12 o superior, 64 bits (arm64)`,
  noRelease: "Todavía no hay una versión publicada.",
  figLabel: "Ejemplo: en la terminal, csign pide NPM_TOKEN para ejecutar npm publish; en el celular aparece la solicitud con Rechazar y Aprobar; la terminal confirma la aprobación sin mostrar el valor.",
  termMotive: "publicar la versión 1.2.0",
  termWaiting: "Esperando tu respuesta en el celular…",
  termApproved: "Aprobado con huella. NPM_TOKEN entregado a npm publish.",
  relayLabel: "Cifrado de extremo a extremo",
  relaySub: "el servidor no puede leerlo",
  phoneNote: "Motivo escrito por Claude, sin verificar",
  phoneAsks: "Pide",
  phoneRun: "Para ejecutar",
  phoneReject: "Rechazar",
  phoneApprove: "Aprobar",
  howTitle: "Cómo funciona",
  howIntro: "Funciona con cualquier agente que pueda ejecutar comandos.",
  how1Title: "Tu agente pide",
  how1Body: "Ejecuta <code>csign pedir</code> con un motivo y el comando que necesita el secreto, o <code>csign aprobar</code> para pedir solo tu permiso.",
  how2Title: "Tú decides en el celular",
  how2Body: "Ves quién pide, qué valor y para qué comando exacto. Apruebas con tu huella; rechazar es un solo toque.",
  how3Title: "El comando corre; el secreto no se ve",
  how3Body: "csign le entrega el valor solo a ese comando, como variable de entorno. No pasa por el chat, el historial ni el repositorio.",
  secTitle: "Seguridad sin letra chica",
  secIntro: "Cada pieza está pensada para que un servidor, una cuenta o un chat filtrado no expongan tus secretos.",
  sec1Title: "Cifrado de extremo a extremo",
  sec1Body: "El celular cifra cada valor para la llave de tu PC, y csign lo descifra solo para entregárselo al comando aprobado.",
  sec2Title: "El servidor solo retransmite",
  sec2Body: "Un Worker de Cloudflare guarda datos cifrados hasta que el otro lado los recoge. No puede leer, falsificar ni repetir solicitudes. Puedes <a href=\"{relay}\">montar el tuyo</a>.",
  sec3Title: "Tu huella para aprobar",
  sec3Body: "Cada aprobación la firma una llave del Android Keystore que exige tu huella; rechazar no la pide. Cada solicitud la firma tu PC emparejado. Las entregas automáticas, si las activas, no piden huella y te avisan después.",
  sec4Title: "Código abierto, sin cuentas",
  sec4Body: "Licencia Apache-2.0. El protocolo, el modelo de amenazas y los vectores de prueba son públicos. Sin registro: emparejas una vez con un QR.",
  secLimitsLink: "Leer el modelo de amenazas",
  installTitle: "Empieza en cuatro pasos",
  installIntro: "Unos minutos, sin cuentas y sin permisos de administrador.",
  appTitle: "Instala la app en tu celular",
  openFile: "Abre el archivo descargado. Si Android lo pide, permite instalar apps desde tu navegador.",
  update: "Si ya la tienes instalada, se actualiza encima y conserva el emparejamiento y tus credenciales.",
  verifyLink: "Comprobar la descarga",
  csignTitle: "Instala csign en el PC",
  csignIntro: "Es el comando que usa tu agente. El instalador comprueba la descarga, lo deja en tu carpeta de usuario y no pide permisos de administrador.",
  csignLinux: "En una terminal",
  csignWindows: "En PowerShell",
  csignExperimental: "Experimental",
  csignNote: "En Windows está en prueba y el programa no tiene firma de editor, así que Windows puede mostrar una advertencia. Aprobar desde el PC y recordar credenciales en él solo funciona en Linux.",
  csignManualLink: "Descargas a mano y huellas SHA-256",
  csignMissing: "El comando para PC todavía no está publicado.",
  selectHint: "Un clic selecciona el comando completo (en el celular, mantenlo presionado).",
  pairTitle: "Empareja el PC con el celular",
  showQr: "En el PC, abre Countersign y toca «Mostrar código QR», o ejecuta en una terminal:",
  scan: "En la app, escanea el código QR y escribe en el PC los 6 dígitos que muestra el celular.",
  pairNote: "Una sola vez. Sin cuentas ni registro.",
  agentTitle: "Enséñale a tu agente",
  agentIntro: "Instala la skill en tus agentes:",
  agentsOthers: "y otros",
  agentNote: "Necesita Node.js. El instalador te pregunta en qué agentes ponerla.",
  verifyTitle: "Comprobar la descarga",
  verifyIntro: "Compara estas huellas SHA-256 con las del archivo que descargaste.",
  verifyRepo: "Esta página y el APK salen del mismo servidor. En la primera instalación, compara la huella del certificado con la <a href=\"{readme}\">publicada en el repositorio</a>; las actualizaciones ya las protege Android.",
  verifyApk: (version) => `App de Android ${version}`,
  fileHash: "SHA-256 del archivo",
  certHash: "SHA-256 del certificado de firma",
  csignManual: (version) => `csign ${version} · descargas a mano`,
  footerTagline: "Secretos y aprobaciones para agentes de IA, con tu huella.",
  footerSource: "Código fuente",
  footerLicense: "Licencia Apache-2.0",
  footerSecurity: "Reportar un problema de seguridad",
  footerThreats: "Modelo de amenazas",
  footerRelay: "Montar tu propio servidor",
  footerBy: "Hecho por",
  how3Art: "el valor no aparece en el chat",
  srvTitle: "Lo que guarda el servidor",
  srvMailbox: "buzón",
  srvData: "datos",
  srvExpires: "vence",
  srvNote: "Ni el motivo, ni el comando, ni el valor: solo datos cifrados, con su tamaño y su hora, hasta que el otro lado los recoge.",
  limTitle: "Lo que no protege",
  lim1: "Un proceso malicioso que corre con tu mismo usuario en el PC.",
  lim2: "Lo que haga el programa aprobado: apruebas el comando, no lo que lea o ejecute después.",
  lim3: "Un celular con root o comprometido.",
  buildFromSource: "Mientras tanto, puedes compilar desde el <a href=\"{repo}\">código fuente</a>.",
  installTitleShort: "Instalar",
  installPending: "Cuando haya una versión publicada, aquí verás los cuatro pasos.",
};

const en: InstallText = {
  title: "Countersign · Secrets and approvals for your AI agent, with your fingerprint",
  description: "Your AI agent asks for a secret or an approval on your PC, and you answer on your phone with your fingerprint. End-to-end encrypted and open source.",
  skip: "Skip to content",
  navHow: "How it works",
  navSecurity: "Security",
  navInstall: "Install",
  langLabel: "Language",
  heroBadge: "Beta · Open source",
  heroTitle: "Your agent asks.<br><span>Your fingerprint answers.</span>",
  intro: "When Claude Code, Codex or Cursor needs a token or your permission, the request goes to your Android phone. Approve with your fingerprint and the secret travels encrypted straight to the command, never into the chat.",
  download: "Download for Android",
  ctaPc: "Install csign on your PC",
  version: (version, megabytes) => `Version ${version} · ${megabytes} MB · Android 12 or later, 64-bit (arm64)`,
  noRelease: "No version has been published yet.",
  figLabel: "Example: in the terminal, csign asks for NPM_TOKEN to run npm publish; the phone shows the request with Reject and Approve; the terminal confirms the approval without showing the value.",
  termMotive: "publish version 1.2.0",
  termWaiting: "Waiting for your answer on the phone…",
  termApproved: "Approved with fingerprint. NPM_TOKEN passed to npm publish.",
  relayLabel: "End-to-end encrypted",
  relaySub: "the server can’t read it",
  phoneNote: "Reason written by Claude, not verified",
  phoneAsks: "Asks for",
  phoneRun: "To run",
  phoneReject: "Reject",
  phoneApprove: "Approve",
  howTitle: "How it works",
  howIntro: "It works with any agent that can run commands.",
  how1Title: "Your agent asks",
  how1Body: "It runs <code>csign pedir</code> (ask) with a reason and the command that needs the secret, or <code>csign aprobar</code> (approve) to ask only for your permission.",
  how2Title: "You decide on your phone",
  how2Body: "You see who is asking, for which value and for exactly which command. Approve with your fingerprint; rejecting is a single tap.",
  how3Title: "The command runs; the secret stays hidden",
  how3Body: "csign hands the value only to that command, as an environment variable. It never goes through the chat, your shell history or the repo.",
  secTitle: "Security, without the fine print",
  secIntro: "Every piece is designed so that a server, an account or a leaked chat can’t expose your secrets.",
  sec1Title: "End-to-end encrypted",
  sec1Body: "The phone encrypts each value to your PC’s key, and csign decrypts it only to hand it to the approved command.",
  sec2Title: "The server only relays",
  sec2Body: "A Cloudflare Worker holds encrypted data until the other side picks it up. It can’t read, forge or replay requests. You can <a href=\"{relay}\">run your own</a>.",
  sec3Title: "Your fingerprint to approve",
  sec3Body: "Every approval is signed by an Android Keystore key that needs your fingerprint; rejecting doesn’t. Every request is signed by your paired PC. Automatic delivery, if you turn it on, skips the fingerprint and notifies you afterwards.",
  sec4Title: "Open source, no accounts",
  sec4Body: "Apache-2.0. The protocol, the threat model and the test vectors are public. No sign-up: you pair once with a QR code.",
  secLimitsLink: "Read the threat model (in Spanish)",
  installTitle: "Get started in four steps",
  installIntro: "A few minutes, no accounts and no administrator rights.",
  appTitle: "Install the app on your phone",
  openFile: "Open the downloaded file. If Android asks, allow your browser to install apps.",
  update: "If you already have it, this updates it in place and keeps your pairing and your credentials.",
  verifyLink: "Verify the download",
  csignTitle: "Install csign on your PC",
  csignIntro: "It’s the command your agent uses. The installer checks the download, puts it in your user folder and does not ask for administrator rights.",
  csignLinux: "In a terminal",
  csignWindows: "In PowerShell",
  csignExperimental: "Experimental",
  csignNote: "Windows support is experimental and the program has no publisher signature, so Windows may show a warning. Approving on the PC and remembering credentials there only work on Linux.",
  csignManualLink: "Manual downloads and SHA-256 fingerprints",
  csignMissing: "The PC command hasn’t been published yet.",
  selectHint: "One click selects the whole command (on a phone, press and hold).",
  pairTitle: "Pair your PC and your phone",
  showQr: "On your PC, open Countersign and tap “Show QR code”, or run this in a terminal:",
  scan: "In the app, scan the QR code, then type on your PC the 6 digits shown on your phone.",
  pairNote: "Only once. No accounts, no sign-up.",
  agentTitle: "Teach your agent",
  agentIntro: "Install the skill in your agents:",
  agentsOthers: "and others",
  agentNote: "Requires Node.js. The installer asks which agents to add it to.",
  verifyTitle: "Verify the download",
  verifyIntro: "Compare these SHA-256 fingerprints with the file you downloaded.",
  verifyRepo: "This page and the APK come from the same server. On your first install, compare the certificate fingerprint with the one <a href=\"{readme}\">published in the repository</a>; Android already protects updates.",
  verifyApk: (version) => `Android app ${version}`,
  fileHash: "SHA-256 of the file",
  certHash: "SHA-256 of the signing certificate",
  csignManual: (version) => `csign ${version} · manual downloads`,
  footerTagline: "Secrets and approvals for AI agents, with your fingerprint.",
  footerSource: "Source code",
  footerLicense: "Apache-2.0 license",
  footerSecurity: "Report a security issue",
  footerThreats: "Threat model",
  footerRelay: "Run your own server",
  footerBy: "Made by",
  how3Art: "the value never shows in the chat",
  srvTitle: "What the server stores",
  srvMailbox: "mailbox",
  srvData: "data",
  srvExpires: "expires",
  srvNote: "No reason, no command, no value: only encrypted data, with its size and time, until the other side picks it up.",
  limTitle: "What it doesn’t protect against",
  lim1: "A malicious process running as your user on the PC.",
  lim2: "What the approved program does: you approve the command, not what it reads or runs next.",
  lim3: "A rooted or compromised phone.",
  buildFromSource: "Meanwhile, you can build from the <a href=\"{repo}\">source code</a>.",
  installTitleShort: "Install",
  installPending: "Once a version is published, the four steps will show up here.",
};

const pt: InstallText = {
  title: "Countersign · Segredos e aprovações para o seu agente, com a sua digital",
  description: "Seu agente de IA pede um segredo ou uma aprovação no PC e você responde no celular com a sua digital. Criptografia de ponta a ponta e código aberto.",
  skip: "Pular para o conteúdo",
  navHow: "Como funciona",
  navSecurity: "Segurança",
  navInstall: "Instalar",
  langLabel: "Idioma",
  heroBadge: "Beta · Código aberto",
  heroTitle: "Seu agente pede.<br><span>Sua digital responde.</span>",
  intro: "Quando o Claude Code, o Codex ou o Cursor precisam de um token ou da sua permissão, o pedido chega no seu celular Android. Você aprova com a digital e o segredo vai criptografado direto para o comando, nunca para o chat.",
  download: "Baixar para Android",
  ctaPc: "Instalar o csign no PC",
  version: (version, megabytes) => `Versão ${version} · ${megabytes} MB · Android 12 ou superior, 64 bits (arm64)`,
  noRelease: "Ainda não há uma versão publicada.",
  figLabel: "Exemplo: no terminal, o csign pede NPM_TOKEN para executar npm publish; o celular mostra o pedido com Recusar e Aprovar; o terminal confirma a aprovação sem mostrar o valor.",
  termMotive: "publicar a versão 1.2.0",
  termWaiting: "Aguardando sua resposta no celular…",
  termApproved: "Aprovado com a digital. NPM_TOKEN entregue ao npm publish.",
  relayLabel: "Criptografia de ponta a ponta",
  relaySub: "o servidor não consegue ler",
  phoneNote: "Motivo escrito pelo Claude, sem verificação",
  phoneAsks: "Pede",
  phoneRun: "Para executar",
  phoneReject: "Recusar",
  phoneApprove: "Aprovar",
  howTitle: "Como funciona",
  howIntro: "Funciona com qualquer agente que consiga executar comandos.",
  how1Title: "Seu agente pede",
  how1Body: "Ele executa <code>csign pedir</code> (pedir) com um motivo e o comando que precisa do segredo, ou <code>csign aprobar</code> (aprovar) para pedir só a sua permissão.",
  how2Title: "Você decide no celular",
  how2Body: "Você vê quem pede, qual valor e para qual comando exato. Aprova com a digital; recusar é um toque só.",
  how3Title: "O comando roda; o segredo não aparece",
  how3Body: "O csign entrega o valor só para esse comando, como variável de ambiente. Ele não passa pelo chat, pelo histórico nem pelo repositório.",
  secTitle: "Segurança sem letras miúdas",
  secIntro: "Cada parte foi pensada para que um servidor, uma conta ou um chat vazado não exponham os seus segredos.",
  sec1Title: "Criptografia de ponta a ponta",
  sec1Body: "O celular criptografa cada valor para a chave do seu PC, e o csign só o decifra para entregá-lo ao comando aprovado.",
  sec2Title: "O servidor só retransmite",
  sec2Body: "Um Worker da Cloudflare guarda dados cifrados até o outro lado buscá-los. Ele não consegue ler, falsificar nem repetir pedidos. Você pode <a href=\"{relay}\">rodar o seu</a>.",
  sec3Title: "Sua digital para aprovar",
  sec3Body: "Cada aprovação é assinada por uma chave do Android Keystore que exige a sua digital; recusar não exige. Cada pedido é assinado pelo PC pareado. A entrega automática, se você ativar, dispensa a digital e avisa depois.",
  sec4Title: "Código aberto, sem contas",
  sec4Body: "Licença Apache-2.0. O protocolo, o modelo de ameaças e os vetores de teste são públicos. Sem cadastro: você pareia uma vez com um QR.",
  secLimitsLink: "Ler o modelo de ameaças (em espanhol)",
  installTitle: "Comece em quatro passos",
  installIntro: "Alguns minutos, sem contas e sem permissão de administrador.",
  appTitle: "Instale o app no celular",
  openFile: "Abra o arquivo baixado. Se o Android pedir, permita instalar apps pelo seu navegador.",
  update: "Se você já tem o app, ele é atualizado e mantém o pareamento e as suas credenciais.",
  verifyLink: "Verificar o download",
  csignTitle: "Instale o csign no PC",
  csignIntro: "É o comando que o seu agente usa. O instalador verifica o download, coloca o programa na sua pasta de usuário e não pede permissão de administrador.",
  csignLinux: "Em um terminal",
  csignWindows: "No PowerShell",
  csignExperimental: "Experimental",
  csignNote: "O suporte ao Windows é experimental e o programa não tem assinatura de editor, então o Windows pode mostrar um aviso. Aprovar no PC e lembrar credenciais nele só funciona no Linux.",
  csignManualLink: "Downloads manuais e impressões SHA-256",
  csignMissing: "O comando para PC ainda não foi publicado.",
  selectHint: "Um clique seleciona o comando inteiro (no celular, toque e segure).",
  pairTitle: "Pareie o PC com o celular",
  showQr: "No PC, abra o Countersign e toque em “Mostrar código QR”, ou execute em um terminal:",
  scan: "No app, escaneie o código QR e digite no PC os 6 dígitos que aparecem no celular.",
  pairNote: "Só uma vez. Sem contas nem cadastro.",
  agentTitle: "Ensine o seu agente",
  agentIntro: "Instale a skill nos seus agentes:",
  agentsOthers: "e outros",
  agentNote: "Requer Node.js. O instalador pergunta em quais agentes instalar.",
  verifyTitle: "Verificar o download",
  verifyIntro: "Compare estas impressões SHA-256 com as do arquivo que você baixou.",
  verifyRepo: "Esta página e o APK vêm do mesmo servidor. Na primeira instalação, compare a impressão do certificado com a <a href=\"{readme}\">publicada no repositório</a>; as atualizações já são protegidas pelo Android.",
  verifyApk: (version) => `App Android ${version}`,
  fileHash: "SHA-256 do arquivo",
  certHash: "SHA-256 do certificado de assinatura",
  csignManual: (version) => `csign ${version} · downloads manuais`,
  footerTagline: "Segredos e aprovações para agentes de IA, com a sua digital.",
  footerSource: "Código-fonte",
  footerLicense: "Licença Apache-2.0",
  footerSecurity: "Reportar uma falha de segurança",
  footerThreats: "Modelo de ameaças",
  footerRelay: "Rodar o seu próprio servidor",
  footerBy: "Feito por",
  how3Art: "o valor não aparece no chat",
  srvTitle: "O que o servidor guarda",
  srvMailbox: "caixa",
  srvData: "dados",
  srvExpires: "expira",
  srvNote: "Nem o motivo, nem o comando, nem o valor: só dados cifrados, com tamanho e horário, até o outro lado buscá-los.",
  limTitle: "Contra o que não protege",
  lim1: "Um processo malicioso rodando com o seu usuário no PC.",
  lim2: "O que o programa aprovado faz: você aprova o comando, não o que ele lê ou executa depois.",
  lim3: "Um celular com root ou comprometido.",
  buildFromSource: "Enquanto isso, você pode compilar a partir do <a href=\"{repo}\">código-fonte</a>.",
  installTitleShort: "Instalar",
  installPending: "Quando houver uma versão publicada, os quatro passos aparecerão aqui.",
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
