# countersign

**English** · [Español](README.es.md)

Your agent asks for a secret or an approval on the PC; you answer on your phone with your fingerprint. The value travels
end-to-end encrypted and reaches only the command that needs it.

```sh
csign pedir --motivo "publish the package" --env NPM_TOKEN -- npm publish

# several values at once, reusing credentials saved on the phone
csign pedir --motivo "upload backup" --env AWS_KEY=@aws-id --env AWS_SECRET=@aws-clave -- ./respaldo.sh

# just approve or reject
csign aprobar --motivo "Delete the old branch?"
```

The app speaks English, Spanish and Portuguese; `csign` speaks Spanish for now (`pedir` = ask, `aprobar` = approve,
`emparejar` = pair).

## How it works

- The PC and the phone pair once by QR code plus a 6-digit code. No accounts, no sign-up.
- Every request is signed by the PC and every answer by a key in the phone's Android Keystore that needs your
  fingerprint. Values are encrypted to the PC's key; the relay never sees them.
- The relay is a Cloudflare Worker that only stores ciphertext until the other side picks it up. It cannot read, forge or
  replay requests or answers. You can [run your own](worker/README.md).
- Optional: a local vault on the PC, opened with a PIN, can approve requests from the desktop and stays in sync with
  the phone. Sharing a phone credential with the PC is opt-in and needs your fingerprint.

The details are in the [protocol](docs/PROTOCOLO.md) and the [threat model](docs/AMENAZAS.md) (both in Spanish), with
test vectors in [`protocolo/`](protocolo) that the Go, TypeScript and Dart code all check.

## Getting started

1. Install the Android app from [countersign.slimes.dev](https://countersign.slimes.dev).
2. Install `csign` on the PC. It needs no administrator rights:

   ```sh
   curl -fsSL https://countersign.slimes.dev/install.sh | sh     # Linux
   irm https://countersign.slimes.dev/install.ps1 | iex          # Windows (PowerShell), experimental
   ```

3. Run `csign emparejar`, or open the desktop app and tap «Show QR code».
4. Scan it with the app and type on the PC the 6 digits shown on the phone.

Before installing you can check that the APK is signed by this project. The SHA-256 fingerprint of its certificate is:

```
6c61feb975e3610375847386bf5224e579db3d1b23643ef9bec4ac109919af5b
```

It works with any tool that runs commands. The [skill](skills/countersign/SKILL.md) teaches your agent to use it. This
line installs it in Claude Code, Codex, Cursor, Gemini CLI, Antigravity, OpenCode and others (needs Node.js):

```sh
npx skills add countersign.slimes.dev -g
```

## Repository

| Folder | What it is |
|---|---|
| [`cli/`](cli) | `csign`, the PC command and local agent (Go) |
| [`app/`](app) | Android app (Flutter, with Kotlin for Keystore and biometrics) |
| [`desktop/`](desktop) | Linux desktop app for the local vault (Flutter) |
| [`worker/`](worker) | Relay (TypeScript, Cloudflare Workers and Durable Objects) |
| [`skills/`](skills) | Skill for coding agents |
| [`docs/`](docs) | Protocol, threat model and design |

## Status

Beta. I use it daily on Linux and Android. `csign` for Windows has only been tested under Wine and is not code-signed.
There is no iOS app.

To report a security issue, see [SECURITY.md](SECURITY.md). Licensed under [Apache-2.0](LICENSE).
