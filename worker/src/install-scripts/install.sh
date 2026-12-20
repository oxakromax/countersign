#!/bin/sh
# Installs csign in ~/.local/bin (or in CSIGN_INSTALL_DIR). Does not need root.
#   curl -fsSL __ORIGIN__/install.sh | sh
set -eu

fail() { echo "Error: $*" >&2; exit 1; }

# Everything is inside a function: a download cut halfway does not run anything.
main() {
  [ "$(uname -s)" = Linux ] || fail "this installer is for Linux. See __ORIGIN__"
  case "$(uname -m)" in
    x86_64|amd64) target=linux-amd64; sum=__SHA_LINUX_AMD64__ ;;
    aarch64|arm64) target=linux-arm64; sum=__SHA_LINUX_ARM64__ ;;
    *) fail "there is no csign build for $(uname -m)." ;;
  esac
  dir="${CSIGN_INSTALL_DIR:-${HOME:?}/.local/bin}"
  command -v sha256sum >/dev/null || fail "sha256sum is missing."
  mkdir -p "$dir"
  tmp="$(mktemp "$dir/.csign.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  trap 'exit 1' HUP INT TERM

  echo "Downloading csign __VERSION__ ($target)..."
  url="__ORIGIN__/csign-$target"
  if command -v curl >/dev/null; then
    curl -fsSL -o "$tmp" "$url" || fail "could not download $url"
  elif command -v wget >/dev/null; then
    wget -qO "$tmp" "$url" || fail "could not download $url"
  else
    fail "curl or wget is needed."
  fi
  echo "$sum  $tmp" | sha256sum -c - >/dev/null 2>&1 ||
    fail "the download does not match its SHA-256. Nothing was installed; try again."
  chmod 755 "$tmp"
  "$tmp" version >/dev/null || fail "csign does not run on this system."
  mv -f "$tmp" "$dir/csign"

  echo "Installed $("$dir/csign" version) in $dir/csign"
  case ":$PATH:" in
    *":$dir:"*) ;;
    *) echo "Add $dir to your PATH to run it as 'csign'." ;;
  esac
  if command -v systemctl >/dev/null && systemctl --user is-active --quiet csign-agente 2>/dev/null; then
    echo "The local agent still runs the old version: systemctl --user restart csign-agente"
  fi
  echo "Next, pair your phone: csign emparejar"
}

main
