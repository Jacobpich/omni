# Omni

**New here? Follow [SETUP.md](SETUP.md)** (or point your Claude at this repo: it reads CLAUDE.md and walks you through it).

Omni lets you run every AI coding chat on your Mac from your iPhone: Claude Code, Codex, OpenCode and local models. It has two parts:

- **Omni Connect** (`mac/`), a menu-bar app on the Mac. It runs the Omni server, which uses the AI tools already installed on that Mac, with that Mac's own logins.
- **Omni** (`ios/`), the iPhone app. It signs in to Omni Connect over [Tailscale](https://tailscale.com). Nothing goes through a cloud relay.
- **Omni for Mac** (`ios/`, built as a Mac app with `ios/build-mac.sh`): the same app on a Mac, with Omni Connect inside it. On the Mac that runs your AI, choose **Use this Mac** (it becomes the host and controls itself). On a laptop, sign in to that Mac with its address and password, exactly like the phone.

Each person runs Omni Connect on their own Mac. Your phone only ever talks to your Mac.

## Set up a Mac (Omni Connect)

1. Install Tailscale on the Mac and the iPhone, and sign both in to the same tailnet.
2. Install and sign in to the AI tools you use:
   - **Claude Code:** install it from https://claude.com/claude-code, then open Terminal, run `claude` and type `/login`. Omni uses this login; Omni never asks for your Claude password.
   - **Codex** (optional): `npm i -g @openai/codex`, then `codex login`.
   - **OpenCode** (optional): see https://opencode.ai.
   - **Local models** (optional): any OpenAI-compatible server (llama.cpp, Ollama, LM Studio). Add it in Omni Connect › Settings › Local models.
3. Open **Omni Connect**. In Settings, set your Omni password.
4. On the iPhone, open Omni. Either scan the code shown in Omni Connect, or type the Mac's address and your password.

The first time Omni Connect opens, it installs the server as a background service (`~/Library/LaunchAgents/app.omni.connect.server.plist`). macOS starts it at login and restarts it within seconds if it ever stops, so the phone stays connected even when the menu-bar app is closed. When you update Omni Connect, opening the new version restarts the service on the new code. Its data lives in `~/Library/Application Support/Omni Connect/`.

To keep a Mac reachable around the clock: turn on automatic login (System Settings › Users & Groups), set it never to sleep (System Settings › Energy), and turn on "Start up automatically after a power failure". Check the service with `launchctl print gui/$(id -u)/app.omni.connect.server`. To remove it, run `launchctl bootout gui/$(id -u)/app.omni.connect.server` and delete that plist.

### Omni for Mac
Put **Omni** in Applications and open it.
- **On the Mac that runs your AI:** click **Use this Mac**. Omni starts Omni Connect (the background server) if it isn't running yet and signs itself in. No password needed: it asks the server on this Mac directly.
- **On another Mac (a laptop):** type the host Mac's Tailscale address and its Omni password, the same as on the phone.

The chat list sits on the left and the open chat on the right. Return sends, Shift-Return starts a new line, and ⌘N starts a new chat.

The chat list puts chats that need you and running chats on top, then every other chat, newest first. A chat that another chat started or forked (the Claude app's "start session" and hand-offs, a Codex fork) is folded under it as a sub-chat: click "3 sub-chats" to show them, newest first. A chat's place counts its sub-chats, so a busy sub-chat brings it up; a sub-chat that needs you or is running shows at the top instead, saying which chat started it.

### Several Claude accounts
If this Mac runs Claude Code under more than one account (each with its own `CLAUDE_CONFIG_DIR`, say Personal and Work), turn on **Separate Claude accounts** in Omni Connect › Settings › AI tools and add each account's folder. Each one then gets its own tab, chats, sign-in and usage on the phone. It's off unless you turn it on; Apply restarts the server.

### Notifications
To get notifications on the lock screen, the Mac needs the Apple Push key of whoever publishes your copy of the iPhone app: a file named `AuthKey_XXXXXXXXXX.p8`, plus that developer's Team ID. Add them in Omni Connect › Settings › Notifications. Each Mac sends its own notifications straight to Apple.

## Build Omni for Mac
```
cd mac && ./build.sh                                   # Omni Connect first; it rides inside Omni for Mac
cd ../ios && IDENTITY="Developer ID Application: …" NOTARIZE=1 ./build-mac.sh   # → ios/build-mac/Omni for Mac.zip
```
Notarizing needs an App Store Connect API key in `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID`.

## Build Omni Connect
```
cd mac && ./build.sh            # → mac/build/Omni Connect.app
IDENTITY="Developer ID Application: …" ./build.sh   # sign for other Macs
```
The app bundles Node and the server, but **not** Claude Code: it uses the Claude Code you installed yourself.

## Build the iPhone app
1. `cp ios/Config/Local.example.xcconfig ios/Config/Local.xcconfig`, then fill in your Apple Team ID and a bundle ID registered to your team, with Push Notifications turned on.
2. Open `ios/ClaudeRemote.xcodeproj` in Xcode and run, or archive it for TestFlight.

`Local.xcconfig` is ignored by git, so your team and IDs stay out of the repo.

## What you can do
- See all chats from Claude Code, Codex and OpenCode, newest first, with sub-chats folded under the chat that started them, plus search and filters.
- Read any chat live, including ones running on the Mac right now.
- Send messages and photos, start new chats in any folder, and pick the model and permission mode.
- Approve or deny tool use, answer questions, approve plans and fill in what an MCP tool asks for, from the phone. Waiting chats show in the list's Needs you group. If Omni can’t confirm your answer, the prompt stays open so you can try again. Omni checks whether the Mac received it and never automatically resends an approval.
- With Settings › Notifications › Also prompts from the Mac's Claude app on, prompts from Claude chats in the Mac app or a terminal show in Omni too (Omni adds a hook to Claude Code's settings).
- Stop a running turn. Chat with local models and web assistants.
- Keep a panel of tabs beside each chat (on the iPhone, from •••): a terminal in the chat's folder, a browser where `localhost` is your Mac, its files, its uncommitted changes and latest commits, and a live iOS simulator you can touch and type into. Also a side chat, and the chat's background tasks.

## Run the server without the Mac app
For development you can run the server directly with your own Node:
```
npm install
node server.mjs                       # personal setup, data in ~/.claude-remote
OMNI_EDITION=connect OMNI_DATA_DIR=/tmp/omni node server.mjs   # same as Omni Connect
```
`bin/claude-remote start|stop|restart|status|pair|logs|login|uninstall` installs it as a LaunchAgent instead.

Environment variables: `OMNI_DATA_DIR` (data folder), `OMNI_EDITION` (`connect` turns off phone-side Claude sign-in), `CR_PORT` (port), `OMNI_CLAUDE_BIN` (path to `claude`), `OMNI_PROJECT_ROOTS` (colon-separated folders that hold your projects).

## Codex and OpenCode details
- **Codex** (`providers/codex.mjs`) reads chats with `codex app-server` and runs a chat with an app-server of its own. Codex lets only one program write to a chat at a time: if the Codex app or a terminal has it open, close it there or use **Send as a copy**.
- **OpenCode** (`providers/opencode.mjs`) talks to the OpenCode background service and starts it if needed. OpenCode chats are shared live between the OpenCode app and the phone.
- To turn one off, set `"codex": false` or `"opencode": false` in the data folder's `config.json` and restart.
- **Terminal** (`providers/terminal.mjs`): each terminal is the user's login shell in a real pseudo-terminal, made with macOS's own `script` (no native npm module). Phones attach over a WebSocket at `/api/terminals/<id>/socket` (`providers/websocket.mjs`), get the last 512 KB of output, then live output. The iPhone and Omni for Mac draw it with [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm); the web page with xterm.js, vendored in `public/vendor/xterm`.
- **The panel's other tabs**: Files, Changes and the browser's tunnel to the Mac's own web servers are in `providers/workspace.mjs`. The simulator is `providers/simulator.mjs`, with a small helper (`providers/sim-helper.m`) that the Mac builds with Xcode's compiler the first time a simulator is shown.
- **Calls to Aster** (`providers/voice.mjs`): if the Mac runs Forge's voice line (`forge-voice`), Forge chats get a phone button. The phone opens `/api/voice/forge` with its Omni key, and the server passes the call through to the voice line with Forge's own token (`~/.forge/ws-token`). The button shows only while the voice line answers `GET /health`. It looks on the Mac's Tailscale address, then 127.0.0.1; set `"forgeVoiceHost"` in `config.json` to use another.
- **Installing from the Apps page** (`providers/apps.mjs`): iOS installs only from HTTPS, so Tailscale Serve has to forward the app hub's `/apps` folder. Run once on the Mac: `tailscale serve --bg --set-path /clauderemote/apps http://127.0.0.1:8798/apps` (8798 is Omni Connect's port). Forward only `/apps`, not the whole server: Serve's requests come from 127.0.0.1, which the Mac-only pages trust. The server checks that an address really reaches it before it hands out install links; until one does, each app's page opens straight from the server and shows that command. Set `"publicURL"` in `config.json` to use another HTTPS address.

## Security
- The server listens only on 127.0.0.1 and the Mac's Tailscale address, never on your Wi-Fi network.
- Phones sign in with your Omni password or a one-time 6-digit code shown on the Mac. Each phone gets its own key; you can sign a phone out in Omni Connect.
- Wrong passwords are rate-limited. Sign-ins are checked against a salted hash; a readable copy is kept in the Mac's own config file (readable only by your Mac user account, like the server's master key) so Omni on that Mac can show it in Settings. Only that Mac can ask for it.
- The server never reads or stores your Claude login; Claude Code keeps it.
- The panel beside a chat (Terminal, Browser, Files, Changes and iOS Simulator): only signed-in devices can use it, with their key, and it works as your Mac user. It's off until you turn on **Allow Terminal, Files and Browser from paired devices** in Omni Connect › Settings › Phone (`"terminal": true` in `config.json`); turning it off again closes whatever is open. Nothing typed or shown in a terminal is logged. Files and Changes only read. The browser can reach web servers running on the Mac (ports from 1024 up), never Omni's own.
