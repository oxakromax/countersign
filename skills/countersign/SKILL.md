---
name: countersign
description: Ask the user for passwords, tokens, data or approvals on their phone with the `csign` command, so the secret never goes through the chat. Use it when a command needs a credential you don't have, or when you need a yes or a piece of data from the user and they may be away from the PC. Don't use it for your own tool permissions, for sudo, or for secrets the project already gets by itself.
---

# Countersign

`csign` sends a request to the user's phone. They approve it with their fingerprint and the value goes only to the
command you named. You never see the secret.

Subcommands and messages are in Spanish. Write `--motivo` and `--etiqueta` in the user's language.

## Before the first request

Run `csign estado`. `Estado: emparejado` means it is ready. Otherwise, don't install or pair anything yourself:

- `csign` not found: tell the user it isn't installed and point them to https://countersign.slimes.dev
- `Sin emparejar`: ask the user to run `csign emparejar` and scan the QR code with the phone app.

## Which command to use

| You need | Command |
|---|---|
| One or more credentials for a command | `csign pedir` |
| A yes or no | `csign aprobar` |
| Data that isn't secret | `csign preguntar` (prints JSON) |

```sh
csign pedir --motivo "publish version 1.4 to npm" --env NPM_TOKEN -- npm publish

# several values; @name suggests a credential saved on the phone
csign pedir --motivo "upload the backup" \
  --env AWS_ACCESS_KEY_ID=@aws-id --env AWS_SECRET_ACCESS_KEY=@aws-key \
  --etiqueta AWS_ACCESS_KEY_ID="AWS key ID" -- ./backup.sh

# the command reads the secret from standard input
csign pedir --motivo "sign in to the image registry" --stdin=@ghcr -- docker login ghcr.io -u USER --password-stdin

csign aprobar --motivo "delete the old branch on the server" -- git push origin --delete old-branch
csign preguntar --motivo "deployment details" --texto REGION --texto DOMAIN
```

`csign --help` lists every option.

## Saved credentials

- Before asking the user for a value, run `csign credenciales` (or `csign credenciales --json`) to see which
  credentials already exist on the phone and on the desktop vault (names and types, never values) and which ones the
  phone answers on its own, with no fingerprint, and until when. Use an existing name with `=@name` instead of asking
  again. It needs the desktop vault open (`csign agente desbloquear`) and vault sync active; if it says it can't list
  them, tell the user and keep going with the normal flow.
- Always name a saved credential with `=@name` (`--env BW_PASSWORD=@bw_pass`, `--stdin=@ghcr`). The phone answers on
  its own, with no fingerprint, only when **every** field names a saved credential with an automatic rule. A field
  without `@name` always needs the fingerprint.
- If the user says a credential is already on the phone or "pre-approved", don't ask for it in the chat: request it
  with its `@name`.
- To keep a value the user wants stored (a token a command just created, for example), pipe it straight from the
  command that produces it, so it never passes through you: `gh auth token | csign boveda agregar gh-token --stdin`.
  Do it only when the user asks. It fails if the name already exists or the desktop vault is locked; tell the user.

## Rules

1. Never ask for a secret in the chat or write one in a command or file. `csign` doesn't accept literal values.
2. Ask only for what that command needs, all in a single request.
3. In `--motivo`, say what you will do and why, in one sentence that makes sense without seeing the chat.
4. Put the real command after `--`. The user reads all of it before approving: avoid long scripts in `sh -c`, and
   never ask to approve one thing in order to do another.
5. Don't try to print, save, encode or transform the secret. `csign` hides its exact value in the output, but it
   can't recognize a transformed version.
6. With `@name`, use the one the user gave you, the one used before or one listed as saved. For a new credential, suggest a short, clear
   name (lowercase letters, digits, `.`, `_` or `-`): the user decides whether to save it.
7. An approval is valid for that command, that one time.

## Wait long enough

`csign` waits for the answer until the request expires: 5 minutes by default; `--vence` accepts `30s` to `15m`.
If your tool stops the command earlier, the request is cancelled. Allow the `--vence` time plus however long the
command takes, or run it in the background and wait for it to finish:

- Claude Code: `timeout: 420000` in Bash (600000 maximum) or `run_in_background`.
- OpenCode: `timeout: 420000` in shell (it stops after 2 minutes by default) or `background`.
- Other tools, such as Codex, Cursor, Gemini CLI or Antigravity: use whatever timeout or background mode they offer.

Before calling `csign`, tell the user in one line that a request is about to reach their phone.

## Exit codes

| Code | What happened | What to do |
|---|---|---|
| 120 | The user denied it | Stop and ask. Don't repeat the request or look for another way |
| 121 | It expired with no answer | Tell the user. Repeat it only if they ask |
| 122 | Not paired, or the keyring is locked | Ask the user to unlock the keyring or run `csign emparejar` |
| 123 | The answer couldn't be verified | Stop and tell the user: it may be a security problem |
| 124 | The network or the server failed | Retry once; if it fails again, tell the user |
| 2 | Wrong options | Fix the command |

Any other code comes from the command you ran. Never run `csign emparejar` or `csign desemparejar` yourself: the user
does that.
