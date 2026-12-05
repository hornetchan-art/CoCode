#!/usr/bin/env bash
# CoCode VPS setup. Run as the user CoCode will log in as (not root):
#
#   curl -fsSL https://raw.githubusercontent.com/hornetchan-art/CoCode/main/server/install.sh | bash
#
# Installs into ~/.cocode: the task runner and the approval server, plus
# Claude Code. With root (or passwordless sudo) it also adds what the system
# needs: curl, python3, swap on small machines, Node.js 24, and Chrome for
# the VPS browser when there's enough memory.
#
# Options (environment variables):
#   COCODE_SYSTEM_ONLY=1   only the system parts (the app runs this as root
#                          before switching to the regular user)
#   COCODE_CHROME=1        install Chrome even on machines with little memory
#   COCODE_CHROME=0        never install Chrome
#
# Safe to run again; it only adds what's missing.
set -uo pipefail

REPO_RAW="${COCODE_RAW:-https://raw.githubusercontent.com/hornetchan-art/CoCode/main}"
BIN="$HOME/.cocode/bin"
NODE_MAJOR=24
say() { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*"; }
die() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

[[ "$(uname)" == "Linux" ]] || die "CoCode's server side runs on Linux."

# Root or passwordless sudo, never a password prompt (nothing here is interactive).
if [[ $EUID -eq 0 ]]; then
  as_root() { "$@"; }
  CAN_ROOT=1
elif command -v sudo >/dev/null && sudo -n true 2>/dev/null; then
  as_root() { sudo -n "$@"; }
  CAN_ROOT=1
else
  as_root() { return 1; }
  CAN_ROOT=0
fi

pkg_install() {
  [[ $CAN_ROOT -eq 1 ]] || return 1
  if command -v apt-get >/dev/null; then
    as_root env DEBIAN_FRONTEND=noninteractive apt-get update -y -qq && as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
  elif command -v dnf >/dev/null; then as_root dnf install -y -q "$@"
  elif command -v yum >/dev/null; then as_root yum install -y -q "$@"
  else return 1; fi
}

fetch() { if command -v curl >/dev/null; then curl -fsSL --retry 2 --connect-timeout 20 "$1"; else wget -qO- --timeout=60 "$1"; fi; }

mem_mb() { awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo; }
swap_mb() { awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo; }

# ---------- system parts (root) ----------

for tool in curl python3; do
  if ! command -v $tool >/dev/null; then
    say "Installing $tool"
    pkg_install $tool || warn "Couldn't install $tool (needs root)."
  fi
done
command -v python3 >/dev/null || die "python3 is required; install it as root and run this again."

# Small machines run out of memory installing Node and running Claude Code,
# which also kills SSH sessions mid-command. Add 2 GB of swap if there's none.
if [[ $CAN_ROOT -eq 1 && "$(mem_mb)" -lt 2048 && "$(swap_mb)" -lt 256 ]]; then
  say "Only $(mem_mb) MB of memory and no swap: adding a 2 GB swap file"
  if [[ ! -f /swapfile ]]; then
    as_root fallocate -l 2G /swapfile 2>/dev/null || as_root dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  fi
  as_root chmod 600 /swapfile && as_root mkswap /swapfile >/dev/null && as_root swapon /swapfile \
    && { grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | as_root tee -a /etc/fstab >/dev/null; } \
    || warn "Couldn't enable swap (some VPS types don't allow it)."
fi

node_major() { node -v 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/'; }
if ! command -v node >/dev/null || [[ "$(node_major)" -lt $NODE_MAJOR ]] || ! command -v npm >/dev/null; then
  if [[ $CAN_ROOT -eq 1 ]]; then
    say "Installing Node.js $NODE_MAJOR (found: $(node -v 2>/dev/null || echo none))"
    if command -v apt-get >/dev/null; then
      fetch https://deb.nodesource.com/setup_${NODE_MAJOR}.x | as_root bash - >/dev/null && pkg_install nodejs
    elif command -v dnf >/dev/null || command -v yum >/dev/null; then
      fetch https://rpm.nodesource.com/setup_${NODE_MAJOR}.x | as_root bash - >/dev/null && pkg_install nodejs
    fi
    hash -r
    [[ "$(node_major)" -ge $NODE_MAJOR ]] || warn "Node.js $NODE_MAJOR didn't install; browser features and the npm fallback need it."
  else
    warn "Node.js $NODE_MAJOR missing or old, and this user has no root access. Run this script as root once (or tap Set up while logged in as root)."
  fi
fi

# Chrome for the VPS browser. Heavy; skipped under 1.5 GB of memory unless asked.
want_chrome="${COCODE_CHROME:-auto}"
if [[ "$want_chrome" == "auto" ]]; then
  [[ "$(mem_mb)" -ge 1536 ]] && want_chrome=1 || want_chrome=0
fi
if command -v google-chrome >/dev/null || command -v google-chrome-stable >/dev/null; then
  :
elif [[ "$want_chrome" == "1" && $CAN_ROOT -eq 1 ]] && command -v npx >/dev/null; then
  say "Installing Google Chrome for the VPS browser"
  as_root env PATH="$PATH" timeout 900 npx -y playwright@latest install --with-deps chrome || warn "Chrome install failed; the VPS browser won't work."
elif [[ "$want_chrome" == "0" ]]; then
  warn "Skipping Chrome ($(mem_mb) MB of memory). The VPS browser stays off; set COCODE_CHROME=1 to install it anyway."
fi
# The VPS browser runs headed inside a virtual display (Xvfb); without it, it falls back to headless.
if { command -v google-chrome >/dev/null || command -v google-chrome-stable >/dev/null; } && ! command -v Xvfb >/dev/null; then
  if command -v apt-get >/dev/null; then xvfb_pkg=xvfb; else xvfb_pkg=xorg-x11-server-Xvfb; fi
  pkg_install $xvfb_pkg || warn "Couldn't install Xvfb; the VPS browser will run headless."
fi

if [[ "${COCODE_SYSTEM_ONLY:-0}" == "1" ]]; then
  say "System parts done."
  exit 0
fi

# ---------- this user's parts ----------

[[ $EUID -eq 0 ]] && warn "You are root. Claude Code refuses the \"auto\" (allow everything) mode as root; a regular user is better."

say "Installing CoCode scripts into $BIN"
mkdir -p "$BIN" "$HOME/.cocode/tasks"
chmod 700 "$HOME/.cocode"
for name in cocode-run cocode-approve; do
  if [[ -n "${COCODE_LOCAL:-}" ]]; then cp "$COCODE_LOCAL/$name" "$BIN/$name"
  else fetch "$REPO_RAW/server/$name" > "$BIN/$name.tmp" && mv "$BIN/$name.tmp" "$BIN/$name" || die "Couldn't download $name."; fi
  chmod 755 "$BIN/$name"
done
touch "$HOME/.cocode/env" && chmod 600 "$HOME/.cocode/env"

# Claude Code: the official installer, with a time limit; npm if that fails.
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"
if ! command -v claude >/dev/null; then
  # A stuck run of our saved copy of the installer, from an earlier attempt.
  # (Matches only that file, never shells that merely mention the URL.)
  pkill -u "$(id -u)" -f "bash $HOME/.cocode/claude-install.sh" 2>/dev/null || true
  say "Installing Claude Code (official installer, up to 5 minutes)"
  fetch https://claude.ai/install.sh > "$HOME/.cocode/claude-install.sh" 2>/dev/null \
    && timeout 300 bash "$HOME/.cocode/claude-install.sh" || warn "The official installer failed or timed out."
  hash -r
fi
if ! command -v claude >/dev/null; then
  if command -v npm >/dev/null; then
    say "Installing Claude Code with npm instead"
    if [[ $EUID -ne 0 ]]; then npm config set prefix "$HOME/.npm-global" >/dev/null; fi
    timeout 900 npm install -g --no-fund --no-audit @anthropic-ai/claude-code || warn "npm install failed."
    hash -r
  else
    warn "npm isn't available for the fallback; install Node.js $NODE_MAJOR as root first."
  fi
fi
command -v claude >/dev/null || die "Claude Code isn't installed. Check the messages above, or ask CoCode's chat to finish the setup."

say "Checking"
python3 "$BIN/cocode-run" version

cat <<'EOF'

Done. One thing left: give Claude Code a key. In the CoCode app, open this
server and tap "Use the app's key", or run `claude` once here to sign in
with a Claude subscription.
EOF
