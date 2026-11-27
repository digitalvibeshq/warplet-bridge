# Warplet MCP Bridge

Small native macOS app to expose and inspect stdio (npx/uvx/bin) MCP servers through localhost URLs. Originally built for [Warplet](https://warplet.app) but works on it's own!

![Overview](./screenshots/overview.png)

![Traffic](./screenshots/traffic.png)

Expose and monitor all your favorite locally runing MCP servers as Streamable HTTP endpoints for your favorite AI agent

## Features

- Turn _any_ local MCP server into a Streamable HTTP `https://127.0.0.1/mcp` endpoint
  - Local binaries `/usr/bin/safaridriver --mcp`
  - NPM `npx -y xxx`
  - `uvx xxx`
- MCP Playground: Try out any MCP tool to see how your server responds
- Monitor request and response pairs flowing through
- Import your MCP servers from `~/.codex`, `~/.claude`, `~/.gemini`, Cursor and more
- Secure token auth stored in keychain
- Detailed server logging

## Install

Requires macOS 15 or later.

1. Download the latest `WarpletBridge-<version>.dmg` from [Releases](https://github.com/digitalvibeshq/warplet-bridge/releases/latest).
2. Open the DMG and drag **Warplet Bridge** into **Applications**.
3. Launch Warplet Bridge from Applications.

The app is signed and notarized by Apple, so it opens without Gatekeeper warnings. It updates itself through Sparkle, and you can check manually with **Check for Updates…** in the app or menu bar menu.

Servers that run through `npx` or `uvx` need Node.js or [uv](https://docs.astral.sh/uv/) installed. Warplet Bridge uses the `PATH` from your login shell, so tools installed with Homebrew, mise, nvm or Volta are found.

## License

Warplet Bridge is source available under the [PolyForm Shield License 1.0.0](LICENSE). You can use it for anything, including at work, and you can read, modify and share the code. You can't use it to build or offer a product that competes with Warplet Bridge or Warplet, whether you charge for it or not.

If you want to use this code, or parts of it, in a product the license doesn't allow, contact [david@digitalvibes.dev](mailto:david@digitalvibes.dev) for a commercial license.

The license doesn't cover the Warplet name and logo.
