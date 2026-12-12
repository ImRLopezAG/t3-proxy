# Changelog

## 0.3.6 — 2026-12-12

- **No keychain prompt at launch.** T3 Proxy writes the hub key into the Codex Proxy and Claude Proxy launchers, so they start without reading the keychain. After an update, a Mac nobody is sitting at no longer hangs on an unanswered prompt with T3 Code showing "Timed out". A key already set in the environment still wins. The launchers are rewritten whenever the key changes and are readable only by you.
- The launchers' helper reads the keychain only when no key is passed in.

## 0.3.5 — 2026-12-11

- **Two Macs, separate logins.** Settings → CLIProxyAPI → Peers lets you add your other Mac by its Tailscale address and SSH user. See [docs/MULTI-MAC.md](docs/MULTI-MAC.md).
- **Sign in on the peer from here.** Start a Claude or Codex login on the other Mac. The sign-in page opens in this Mac's browser, and the new login is saved on the peer with its own tokens.
- **Peer fallback.** When every local account for a request is unavailable, Claude Proxy and Codex Proxy clients retry it on the peer's proxy. If the peer can't be reached, you get the local error right away. A small front door on 127.0.0.1:8319 runs as a LaunchAgent so running sessions survive app restarts.
- **Login health.** Logins that need signing in again, keep failing to refresh, stay disabled or have expired now get a notification, repeated daily, and a status in the panel and in Accounts. This includes logins that were already broken before you updated.
- **Copied login warning.** T3 Proxy warns you when both Macs hold the same copied login. The check compares salted fingerprints, and no token ever leaves its Mac.

## 0.3.4 — 2026-12-03

- **Set up from scratch.** Settings → T3 Proxy → Setup has a **Set Up Everything** button that installs CLIProxyAPI with Homebrew, configures and starts it, installs Codex CLI and Claude Code if they're missing, and creates the Codex Proxy and Claude Proxy folders and T3 Code providers. Each step can also be run on its own.
- Configuring the hub creates its management key, limits it to this Mac (a fresh Homebrew install listens on every network interface), and replaces the template's placeholder client keys with a real one. The config is backed up first. A hub that T3 Proxy already manages is never reconfigured.
- The hub key for Codex Proxy and Claude Proxy is created automatically when they need it, and added back if the hub loses it.
- Running setup again refreshes T3 Proxy's own launchers instead of stopping on a conflict when the app has moved.

## 0.3.3 — 2026-12-03

- The setup guide opens by itself after install (and once after this update) when something is still missing.
- The panel's Getting started card and Settings → T3 Proxy → Setup now include the T3 Code steps: **Hub key for T3 Code** and **T3 Code providers**, each one click away. The card stays until they are done.
- Setup is the first page under Settings → T3 Proxy, and the menu bar icon's right-click menu has **Setup Guide…**.

## 0.3.2 — 2026-12-02

- Settings → T3 Code now has a Proxy client setup section. **Create Key** generates a new hub client key, adds it to the hub and saves it in the Keychain without showing it. **Set Up Providers** adds Codex Proxy and Claude Proxy to T3 Code, pointed at the hub.
- Getting Started has the same Create Key button, so you no longer have to paste a client key by hand.
- T3 Code's hub checks recognize T3 Proxy's own launchers and compare the Keychain key, instead of reporting a missing key.

## 0.3.1 — 2026-11-24

- Re-sign in to an existing Claude or Codex OAuth account from its account inspector or context menu. This requires a CLIProxyAPI hub that supports targeted sign-in.
- Preserve Team Limit Guard pauses when the hub is slow to confirm them, including across app restarts.

## 0.3.0 — 2026-11-16

T3 Proxy brings account management, quota monitoring, plugins and shared MCP connections into one Settings window, with concurrent T3 Code activity visible in the menu bar.

### Accounts and quotas

- Combine quota and usage views in Dashboard, with statistics, history and account details.
- Keep accounts in a searchable table grouped by provider, with compact quota bars and an inspector. Add accounts from a dialog.
- Group compact menu accounts by provider and use nicknames without redundant subscription codes.
- Show provider quota exhaustion as Limited, keeping authentication and service failures distinct.
- Show Claude's actual reset grants, availability and expiry, including separate weekly and Fable grants. Redeem supported resets in the app with confirmation.
- Keep banked Codex resets accessible for paused accounts without enabling routing or consuming a reset automatically.
- Preserve live usage-history snapshots and rebuild missing cached copies.

### Plugins and MCP connections

- Manage installed hub plugins and browse the plugin store from the native app. Plugin management requires a compatible CLIProxyAPI build.
- Add an existing MCP connection once and share its account binding with Codex Proxy, Claude Proxy, or both. Separate named connections retain separate local identities.
- Offer quick connections for Gmail through Pipedream, GitHub, Linear, Notion, Neon, Vercel, WorkOS and Firecrawl, plus custom HTTP and local servers.
- Keep Connectors inside Plugins. Setup preserves existing tools and inference configuration while creating missing isolated profiles, customization links and T3 Code provider registrations.

### Menu bar and threads

- Choose the classic T3 icon or a layered animated orb with automatic menu-bar contrast and custom state colors.
- Show working, background/waiting and needs-you on separate surfaces. Snoozed work appears as still silver geometry, with no additional symbols.
- Preserve motion through state, speed and color changes. Keep idle and Reduce Motion static.
- Defer completion effects until observed child threads and background work settle; show snoozed threads separately in the thread list.
- Use thin native scrollbars throughout the app and retain side hover cards in the compact menu.

### Requirements and limits

- Requires macOS 26 or later on Apple silicon and a local CLIProxyAPI hub. Shared MCP connections additionally require a compatible installed Codex CLI; transport characterization used Codex 0.169.0.
- Gmail uses Pipedream's existing MCP service and consent flow. Real Gmail search, messages, attachments and multiple upstream OAuth account bindings have not been verified. Fixture transport checks do not establish live service access.
- Activity follows T3 Code thread summaries; real token streaming is not detected.
- Releases remain ad-hoc signed and are not notarized. macOS may ask for Keychain access again after updating.

Earlier releases: [0.2.1](https://github.com/ImRLopezAG/t3-proxy/releases/tag/v0.2.1), [0.2.0](https://github.com/ImRLopezAG/t3-proxy/releases/tag/v0.2.0), [0.1.0](https://github.com/ImRLopezAG/t3-proxy/releases/tag/v0.1.0).
