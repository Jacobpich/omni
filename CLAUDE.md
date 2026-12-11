# Omni — notes for Claude

If someone pointed you at this repo and asked you to set it up, **follow [SETUP.md](SETUP.md) from top to bottom.**
- Run the steps you can run yourself: installs, checks, downloading the release.
- Stop and ask the person to do every step marked **(you)**: Tailscale sign-in, `claude /login`, clicking "Use this Mac", choosing the password, and the iPhone and TestFlight steps.
- Check each step with its check command before moving on. Finish by confirming `curl -s http://127.0.0.1:8790/api/hello` answers, then walk them through pairing their iPhone from Omni › Settings › Connections.

Rules:
- Never ask for, type or store the person's Claude, Apple or Tailscale passwords. They sign in themselves.
- Push keys (`*.p8`) are private. They never go in this repo.
- Don't restart the background server (`app.omni.connect.server`) while a chat is running from the phone: it would cut the reply off.

The project is laid out like this:
- `server.mjs` + `providers/`: the Node server.
- `mac/`: Omni Connect, the menu-bar host app.
- `ios/`: the iPhone app, which also builds as Omni for Mac.
- `public/`: the web fallback.

See README.md for development.
