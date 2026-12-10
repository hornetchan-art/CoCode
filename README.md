# CoCode

An iPhone app for chatting with Claude and getting work done, in the look of [VISION-Ping](https://github.com/hornetchan-art/VISION-Ping) and [Vpin](https://github.com/hornetchan-art/Vpin):

- **Chat** like OpenCat: the Anthropic Messages API with your own key, streaming, Markdown and code blocks, images, a model picker per chat, and bots: presets with their own instructions, model, temperature and tools (hold the new-chat button to pick one; share one as a link). All chats are searchable; you can rename, export as Markdown, regenerate the last reply or edit and resend the last message, see the tokens each chat used, and back up every chat and bot to a file.
- **In-app browser** that the chat can drive: open pages, read them, click, type, scroll, take screenshots. You watch it happen and approve risky steps.
- **Claude Code on your VPS over SSH**: start a task in a folder on the server, watch it live, approve its tool calls from the phone, follow up in the same session. It keeps running when you close the app. While it works you can add messages, interrupt it, or change its permission level; you answer its questions and approve its plans on the phone, attach photos and files, use slash commands and skills, pick the effort level, and follow its todo list.
- **Browsers for VPS tasks**: a Chrome on the VPS (Playwright MCP, headed in a virtual display), or Chrome on your own Mac through an SSH tunnel.

Simplified Chinese UI for `zh-*` system languages, English otherwise.

## How it fits together

```
iPhone (CoCode)
 ├─ Chat ──────────────► api.anthropic.com (your API key, from the phone)
 │   └─ browser_* tools ► in-app WKWebView
 │   └─ vps_* tools ─────┐
 └─ Tasks ── SSH ────────┴► VPS: ~/.cocode/bin/cocode-run
                               └─ claude -p --output-format stream-json
                                   ├─ cocode-approve (MCP) ◄── approvals from the phone
                                   └─ Playwright MCP ─► Chrome on the VPS (Xvfb)
                                                     └► Chrome on your Mac (ssh -R tunnel)
```

The app runs `cocode-run` over SSH. Each task gets a folder in `~/.cocode/tasks/<id>/` with Claude Code's output (`events.jsonl`), so the app can disconnect and catch up later. Everything you type travels as base64 JSON, so the remote shell never interprets it.

When a task asks first, Claude Code calls the `cocode-approve` MCP tool. It writes the request to the task folder and waits until the phone writes an answer. The same tool carries Claude Code's questions (AskUserQuestion) and plan approvals (ExitPlanMode). Messages go to Claude Code on stdin as stream-json, so `cocode-run send` can add a message, interrupt, or change the mode while a run is going.

`sudo` in a task, and in the chat's VPS commands and terminal, always asks the phone, in every mode including Allow all. Set up (as root) installs `server/cocode-sudo` to `/usr/local/sbin`, a key readable only by root in `/etc/cocode/sudo.key`, and a sudoers rule that lets `cocode` run that one program as root and nothing else. A task's `sudo` goes through it: it writes a Sudo request to the task folder and runs the command only if the answer carries an HMAC of that exact request made with the key, which the phone keeps in its Keychain. The task user can't read the key, so Claude Code can't approve its own sudo, and editing the request on the server only makes the check fail.

## Set up the VPS

Use a regular user, not root. Claude Code refuses the "Allow all" mode as root.

```sh
curl -fsSL https://raw.githubusercontent.com/hornetchan-art/CoCode/main/server/install.sh | bash
claude        # sign in once with a Claude subscription
```

To use an API key or a compatible gateway instead, open the server in the app and tap **Use the app's key**. It copies the app's base URL and key into `~/.cocode/env` on the server (mode 600) as `ANTHROPIC_BASE_URL` and `ANTHROPIC_API_KEY`, which Claude Code reads. The key is sent over the SSH channel's stdin so it doesn't show up in the server's process list; if a server doesn't pass stdin through, the app falls back to a command argument, which is briefly visible to other users on the same server.

The installer adds Claude Code and the CoCode scripts. With root or passwordless sudo it also adds curl and python3 if missing, a 2 GB swap file on machines with under 2 GB of memory and no swap, Node.js 24, and Chrome plus Xvfb for the VPS browser, which runs headed in a private virtual display (skipped under 1.5 GB of memory; `COCODE_CHROME=1` forces it). If the official Claude Code installer fails or takes over 5 minutes, it falls back to npm.

Easier: add the server in the app and tap **Set up**. Logged in as root, it installs the system parts, creates a regular user `cocode` with the phone's key, sets up phone-approved sudo for it, switches to it, and installs Claude Code there. The install runs in the background on the server, so closing the app doesn't stop it. If a step fails, ask the chat to finish the setup; it can run commands on the server with your approval. The app's server settings also have an "Install on server" button that runs the same command.

Then in the app go to Settings, copy the phone's SSH public key, and add it on the VPS:

```sh
echo 'ssh-ed25519 AAAA... cocode' >> ~/.ssh/authorized_keys
```

Add the server in Settings and tap **Test connection**. The first connection remembers the server's host key, and later connections must present the same key.

## Use Chrome on your Mac

```sh
bash mac/cocode-mac-bridge.sh user@your-vps
```

This opens Chrome with a separate "CoCode" profile and forwards its DevTools port to `127.0.0.1:9333` on the VPS. Chrome doesn't allow remote control of your everyday profile, so sign in to the sites you need in this window once. Then pick **My Mac** as a task's browser. Anyone who can run programs on the VPS can control that Chrome window, so only do this with a VPS that is yours alone.

## Install on iPhone

Every push builds an unsigned `CoCode.ipa` (Actions → a run → Artifacts). Install it with [Sideloadly](https://sideloadly.io) and a free Apple ID: turn on Developer Mode, trust your Apple ID under Settings → General → VPN & Device Management, and reinstall every 7 days. CoCode needs no special entitlements, so everything works with a free account except push notifications.

To build locally: `brew install xcodegen && xcodegen && open CoCode.xcodeproj`.

## Housekeeping on the server

Deleting a task also removes the files uploaded for its last run. Tasks → ⋯ deletes the records of tasks that ended over 7, 30 or 90 days ago (`cocode-run prune <days>`); running ones stay. Uploads and finished background jobs' files older than 14 days are removed automatically, at most twice a day, and each task's `supervisor.log` keeps only its newest part once it passes 1 MB.

## Notifications

Settings → Notifications turns on a background check: while CoCode is closed, iOS wakes it now and then (at most every 15 minutes, less often in Low Power Mode or when you rarely open the app) to list the current server's tasks, and it notifies you when one finishes, fails or waits for your OK. These are local notifications, so they work with a free Apple ID.

## Safety

- The API key, server passwords and the SSH private key are stored in the iOS Keychain on this device only.
- The in-app browser never types into password or payment fields. Submit-like clicks, sensitive fields and pressing Enter need your OK by default (Settings → Confirm browser actions).
- VPS tasks have four permission levels. **Plan only** reads. **Ask first** asks before edits and commands. **Edit files** asks only before commands. **Allow all** never asks.

## Layout

| Path | What it is |
|------|------------|
| `App/Chat/` | Conversations, tool definitions, the tool loop |
| `App/Browser/` | In-app browser and the page script the tools use |
| `App/SSH/` | SSH session (Citadel), host-key check, `cocode-run` client (tasks; `+ChatTools` for the chat's terminal, files and jobs; `+Setup` for installing and configuring) |
| `App/Tasks/` | Task list, live transcript, approvals |
| `App/Claude/` | Messages API client and stream parser |
| `server/` | `cocode-run`, `cocode-approve`, `cocode-sudo`, `install.sh` (Python 3 standard library); tests in `server/tests` (`python3 -m unittest discover -s server/tests`) |
| `Tests/` | Unit tests for chats, bots, requests and the task transcript (`xcodebuild test -scheme CoCodeTests`) |
| `mac/` | Mac Chrome bridge |

## License

MIT, see [LICENSE](LICENSE). Uses [Citadel](https://github.com/orlandos-nl/Citadel) (MIT), SwiftNIO and swift-crypto (Apache 2.0), and [Playwright MCP](https://github.com/microsoft/playwright-mcp) (Apache 2.0) on the server. Claude Code is installed from Anthropic and governed by Anthropic's terms. CoCode is not affiliated with Anthropic, OpenCat or Meta.
