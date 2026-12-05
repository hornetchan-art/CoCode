#!/usr/bin/env bash
# CoCode VPS setup. Run as the user CoCode will log in as (not root):
#
#   curl -fsSL https://raw.githubusercontent.com/hornetchan-art/CoCode/main/server/install.sh | bash
#
# Installs into ~/.cocode: the task runner and the approval server. Also
# installs Claude Code (official installer) and, for the VPS browser, Node.js
# and Google Chrome if they are missing (these two need sudo).
# Safe to run again; it only adds what's missing.
set -euo pipefail

REPO_RAW="${COCODE_RAW:-https://raw.githubusercontent.com/hornetchan-art/CoCode/main}"
BIN="$HOME/.cocode/bin"
say() { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*"; }

[[ "$(uname)" == "Linux" ]] || { echo "CoCode's server side runs on Linux." >&2; exit 1; }

SUDO=""
if [[ $EUID -eq 0 ]]; then
  warn "You are root. Claude Code refuses the \"auto\" (allow everything) mode as root."
  warn "Better: create a user (adduser cocode), then run this script as that user."
elif command -v sudo >/dev/null && sudo -n true 2>/dev/null; then
  SUDO="sudo"
elif command -v sudo >/dev/null; then
  SUDO="sudo"
  say "Some steps need sudo; you may be asked for your password."
fi
as_root() { if [[ $EUID -eq 0 ]]; then "$@"; elif [[ -n "$SUDO" ]]; then sudo "$@"; else return 1; fi; }

# python3 runs the CoCode scripts.
if ! command -v python3 >/dev/null; then
  say "Installing python3"
  if command -v apt-get >/dev/null; then as_root apt-get update -y && as_root apt-get install -y python3
  elif command -v dnf >/dev/null; then as_root dnf install -y python3
  else echo "Please install python3 and run this again." >&2; exit 1; fi
fi

say "Installing CoCode scripts into $BIN"
mkdir -p "$BIN" "$HOME/.cocode/tasks"
chmod 700 "$HOME/.cocode"
for name in cocode-run cocode-approve; do
  if [[ -n "${COCODE_LOCAL:-}" ]]; then cp "$COCODE_LOCAL/$name" "$BIN/$name"
  else curl -fsSL "$REPO_RAW/server/$name" -o "$BIN/$name"; fi
  chmod 755 "$BIN/$name"
done
touch "$HOME/.cocode/env" && chmod 600 "$HOME/.cocode/env"

# Claude Code, official native installer (puts `claude` in ~/.local/bin).
export PATH="$HOME/.local/bin:$PATH"
if ! command -v claude >/dev/null; then
  say "Installing Claude Code"
  curl -fsSL https://claude.ai/install.sh | bash
fi

# Node.js 24 (current LTS) runs the Playwright MCP server for the browser features.
NODE_MAJOR=24
node_major() { node -v 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/'; }
if ! command -v node >/dev/null || [[ "$(node_major)" -lt $NODE_MAJOR ]]; then
  say "Installing Node.js $NODE_MAJOR (found: $(node -v 2>/dev/null || echo none))"
  if command -v apt-get >/dev/null && as_root true; then
    curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | as_root bash -
    as_root apt-get install -y nodejs
  elif command -v dnf >/dev/null && as_root true; then
    curl -fsSL https://rpm.nodesource.com/setup_${NODE_MAJOR}.x | as_root bash -
    as_root dnf install -y nodejs
  else
    warn "Couldn't install Node.js $NODE_MAJOR (needs apt or dnf, and sudo). Browser features need node $NODE_MAJOR+ and npx."
  fi
  hash -r
fi

# Google Chrome for the VPS browser (Playwright MCP uses the "chrome" channel).
if command -v npx >/dev/null && ! command -v google-chrome >/dev/null && ! command -v google-chrome-stable >/dev/null; then
  say "Installing Google Chrome for the VPS browser"
  if as_root true; then
    as_root env PATH="$PATH" npx -y playwright@latest install --with-deps chrome || warn "Chrome install failed; the VPS browser won't work."
  else
    warn "Installing Chrome needs sudo; skipped. The VPS browser won't work until Chrome is installed."
  fi
fi

say "Checking"
python3 "$BIN/cocode-run" version

cat <<'EOF'

Done. Two things left:

1. Sign Claude Code in once, on this server:
     claude
   with your Claude subscription. Or, to use an API key or gateway, open
   this server in the CoCode app and tap "Use the app's key".

2. In the CoCode app: Settings -> Servers -> add this server, copy the
   app's public key, and append it here:
     echo 'ssh-ed25519 AAAA... cocode' >> ~/.ssh/authorized_keys
EOF
