# Setting up Omni on a new Mac and iPhone

This guide is written so a person **or their Claude** can follow it from top to bottom. Steps marked **(you)** need the person at the keyboard: a sign-in, a password or a tap on the phone. Everything else Claude can run.

When you're done:
- **The Mac (the host)** runs Omni Connect in the background, all the time. It drives this Mac's own Claude Code, Codex, OpenCode and local models, using this Mac's own logins.
- **The iPhone** runs Omni from TestFlight and controls every chat on the Mac from anywhere, over Tailscale.
- **Any other Mac** (a laptop) can run Omni for Mac as a remote for the host.

Nothing goes through a cloud server: the phone talks straight to your Mac over your own Tailscale network.

---

## 0. What you need
- A Mac with Apple silicon (M1 or later), macOS 14 or newer.
- An iPhone with iOS 17 or newer.
- A Claude subscription (Pro or Max) for Claude Code. Codex (ChatGPT plan) and OpenCode are optional.
- A TestFlight invite for the iPhone app, from whoever shared this repo with you.

## 1. Tailscale on the Mac and the iPhone **(you)**
Tailscale makes a private network between your own devices.
1. On the Mac: install Tailscale from https://tailscale.com/download/mac (or `brew install --cask tailscale`), open it and sign in.
2. On the iPhone: install Tailscale from the App Store and sign in **with the same account**.
3. Check on the Mac (Claude can run this):
   ```bash
   /Applications/Tailscale.app/Contents/MacOS/Tailscale status
   ```
   Both the Mac and the iPhone should be listed.

## 2. Claude Code on the Mac
1. Install it (Claude can run this):
   ```bash
   curl -fsSL https://claude.ai/install.sh | bash
   ```
2. **(you)** Sign in: open Terminal, run `claude`, type `/login` and finish in the browser. Omni uses this login. Omni never asks for or stores your Claude password.
3. Check:
   ```bash
   claude --version
   ```

Optional extras:
- **Codex:** `npm i -g @openai/codex`, then **(you)** `codex login`.
- **OpenCode:** see https://opencode.ai.
- **Local models:** any OpenAI-compatible server (llama.cpp, Ollama, LM Studio). Add it later in Omni › Assistants › Add an assistant.

## 3. Install Omni for Mac (it includes the host)
Use the ready-made, notarized app from this repo's **Releases** page. Inside a clone of this repo, Claude can run:
```bash
gh release download --pattern 'Omni-for-Mac.zip' --clobber -D /tmp/omni-install   # run inside the clone
ditto -x -k /tmp/omni-install/Omni-for-Mac.zip /tmp/omni-install
rm -rf /Applications/Omni.app && ditto /tmp/omni-install/Omni.app /Applications/Omni.app
open /Applications/Omni.app
```
(No `gh`? Download `Omni-for-Mac.zip` from the Releases page in a browser, unzip it and drag **Omni** into Applications.)

**(you)** In Omni, click **Use this Mac**. This:
- starts **Omni Connect** (inside Omni.app);
- installs the always-on background server, a LaunchAgent named `app.omni.connect.server` on port 8790;
- signs this Mac in to it.

From then on, the server starts at login and restarts itself within seconds if it ever stops, whether Omni is open or not.

Check the server (Claude can run this):
```bash
launchctl print gui/$(id -u)/app.omni.connect.server | grep -E "state =|runs ="
curl -s http://127.0.0.1:8790/api/hello
```
The second line should print something like `{"app":"omni",…,"edition":"connect"}`.

Keep Omni.app in Applications: the background server runs from inside it.

## 4. Choose the password **(you)**
In Omni on the Mac, open **Settings**. At the top:
- **Mac address:** this Mac's Tailscale name. It has a Copy button.
- **Password:** if it says there's no password yet, type one (6+ characters) and click **Save**. It then shows here with a Copy button.
- **Connections:** a QR code for adding a phone, and the list of signed-in devices.

## 5. The iPhone app **(you)**
1. Open the TestFlight invite email on the iPhone, install **TestFlight**, then install **Omni**.
2. On the Mac, open Omni › Settings › **Connections**.
3. Point the iPhone's camera at the QR code and tap the Omni link. The phone signs in, no password needed.
   - Or, in Omni on the phone, type the Mac address and password from Settings.
4. Allow notifications when Omni asks.

## 6. Notifications on the lock screen (optional)
For notifications to reach the phone when Omni is closed, the Mac needs the Apple Push key of whoever publishes the TestFlight app. They send you, privately and never through GitHub:
- a file named `AuthKey_XXXXXXXXXX.p8`;
- their Team ID.

**(you)** Add them in Omni Connect › Settings › Notifications. Open Omni Connect from the menu bar icon, or from `/Applications/Omni.app/Contents/Library/LoginItems/Omni Connect.app`.

Without the key, notifications only arrive while Omni is open on the phone.

## 7. Keep the Mac reachable around the clock (recommended)
**(you)** In System Settings:
- **Users & Groups:** turn on automatic login. This needs FileVault off; skip it if you want FileVault on, and the server will start once you log in.
- **Energy:** prevent automatic sleep, and turn on "Start up automatically after a power failure".

Claude can set the sleep part with `sudo pmset -a sleep 0 autorestart 1`, which asks for your password.

## 8. A laptop as a second remote (optional)
On the laptop:
1. Install Tailscale with the same account.
2. Install Omni for Mac (step 3).
3. On the sign-in screen, **don't** click Use this Mac. Type the host Mac's address and password from its Settings.

---

## Using it
- **Chats:** every Claude Code, Codex and OpenCode chat on the Mac, live. Send messages and photos (on a Mac, drag a screenshot in), start new chats in any folder, approve tool use and plans, and stop a turn.
- **Assistants:** local models and web assistants (ChatGPT dots, Claude, Gemini…) in one list. Press and hold to reorder.
- **Usage:** Claude's and Codex's weekly plan usage, shown as rings on the phone and bars on the Mac.
- **Apps** (iPhone only): installs iPhone builds that Claude made on the Mac.

## Troubleshooting
- **The phone can't reach the Mac.** Check that Tailscale is on, on both, with the same account. Then run `curl -s http://127.0.0.1:8790/api/hello` on the Mac. If nothing answers, run `launchctl kickstart -k gui/$(id -u)/app.omni.connect.server`.
- **Claude chats don't start.** Run `claude` in Terminal and check that you're signed in (`/login`).
- **Logs:** `~/Library/Application Support/Omni Connect/server.log`.
- **Remove everything:**
  ```bash
  launchctl bootout gui/$(id -u)/app.omni.connect.server
  rm ~/Library/LaunchAgents/app.omni.connect.server.plist
  rm -rf /Applications/Omni.app "$HOME/Library/Application Support/Omni Connect"
  ```

## Building from source (instead of the release)
Needs Xcode 26 or newer.
```bash
npm install
cd mac && IDENTITY=- ./build.sh                 # Omni Connect, signed for this Mac only
cd ../ios && cp Config/Local.example.xcconfig Config/Local.xcconfig   # fill in your Team ID + bundle ID
IDENTITY=- ./build-mac.sh                       # Omni for Mac → ios/build-mac/Omni.app
```
The iPhone app built from source needs your own Apple Developer account and bundle ID (see README). The TestFlight build is easier.
