---
title: Multi-Mac Resilience - Plan
type: feat
date: 2026-12-10
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Multi-Mac Resilience - Plan

## Goal Capsule

- **Objective:** A user who runs T3 Proxy and CLIProxyAPI on two Macs keeps working when one Mac's logins fail. They learn about a dead or shared login the day it happens, not days later. They can give the other Mac fresh logins without walking over to it.
- **Means:** Remote login runs CLIProxyAPI's own login on the peer over SSH (KTD1). Peer fallback is a T3-owned loopback front door, run as a LaunchAgent, that replays exhausted requests to the peer through an SSH tunnel (KTD2, KTD3, KTD11). Health and duplicate-login detection come from a local auth-dir scanner and the management API (KTD5, KTD6).
- **Authority:** Product behavior: Requirements (R-IDs) win. Implementation mechanism: KTDs win within those R-IDs. Units override neither.
- **Execution profile:** One PR on `feat/multi-mac-resilience`. Swift package, swift-testing, `swift test`. No change to the running hub, auth files or settings on either Mac during development (R17).
- **Stop conditions:** Stop and report if CLIProxyAPI's login over SSH cannot complete through a forwarded callback port and cannot complete through pasted-URL stdin either. Also stop if the Claude Code launcher cannot be pointed at the front door without editing the user's existing `settings.json` (see Open Questions).
- **Finishing:** `ce-work` implements and verifies. Merging stays with the user.

---

## Product Contract

### Summary

T3 Proxy gains a Peers area. There the user registers their other Mac by its Tailscale address and SSH user. From it they can:
- start a Claude or Codex login that lands on the peer;
- let this Mac borrow the peer's proxy only when every local account is unavailable;
- see which logins on either Mac are dead, failing to refresh, stuck disabled, expired, or shared between the two Macs.

Health problems on this Mac also raise a macOS notification.

### Problem Frame

The user's OAuth auth files were copied from the MacBook to the Mac Studio. Claude and Codex rotate refresh tokens, so whichever Mac refreshes second gets `invalid_grant`. Its proxy then answers 503 `auth_unavailable`. This has broken three times in two days. One Claude login (`richy.feliz`) has been dead since Dec 7 and nobody noticed. The MacBook is often offline for an hour, and the Studio's office Wi-Fi drops, so any design that needs both Macs online, or makes one depend on the other, fails in normal use.

### Key Decisions

- Each Mac keeps its own independent OAuth logins. Governs R1, R4. (session-settled: user-directed — chosen over syncing or pushing tokens between Macs: refresh-token rotation breaks sync whenever one Mac is offline during a refresh)
- Peer fallback, not a hub. Governs R6, R7. (session-settled: user-directed — chosen over one Mac or a paid cloud server as central hub: neither Mac may be a dependency, and a paid server is out)
- Fallback fires only when every local account for the request is unavailable. An unreachable peer fails fast with the local error. Governs R6, R8. (session-settled: user-directed — chosen over load-balancing to the peer or routing to it first: no dependency on the peer during normal operation)
- Remote login runs CLIProxyAPI's login on the peer over SSH, forwards the callback port and opens the sign-in page locally. Governs R1, R2. (session-settled: user-approved — chosen over logging in locally and copying the auth file to the peer: the peer must get its own independent tokens)
- Duplicate logins are detected with a non-reversible fingerprint. Raw tokens are never sent or displayed. Governs R13, R14. (session-settled: user-directed — chosen over comparing raw tokens or auth files across peers: secrets must never leave the machine or show in the UI)
- Health alerts are a macOS notification plus an in-app status. Governs R10, R11. (session-settled: user-approved — chosen over logs only: a dead login went unnoticed for days)

### Requirements

**Peers**
- R0. The user can register one or more peers by display name, Tailscale address and SSH user. Addresses outside Tailscale ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, `*.ts.net`) are rejected.
- R5. The user can test a peer connection and sees a plain-language result: reachable, SSH refused, host key unknown, or peer T3 Proxy missing or too old.

**Remote login**
- R1. From this Mac, the user can start a Claude or Codex login whose new credential is written on the peer by the peer's CLIProxyAPI.
- R2. The sign-in page opens in this Mac's browser, and the provider's callback reaches the peer's login process through a forwarded port.
- R3. When the callback does not arrive, the user can paste the browser's redirect URL and the login completes on the peer.
- R4. The login can be cancelled, and it ends with a clear success or failure. It never copies auth files between Macs.

**Peer fallback**
- R6. Clients started through T3's launchers send every request to this Mac's own proxy first.
- R7. The same request is retried against the peer's proxy only when the local proxy answers that no local credential can serve it: `auth_unavailable`/`auth_not_found` (503), all credentials cooling down (429 `model_cooldown` or "are cooling down"), or `upstream_authentication_required`.
- R8. When the peer is unreachable or its tunnel is down, the client gets the local error immediately, with no wait for the peer.
- R9. Peer traffic travels only over SSH to the configured Tailscale address. Neither Mac's proxy is ever bound beyond loopback.
- R15. If T3 Proxy is not running, launched clients still reach the local proxy directly.

**Account health**
- R10. Each local login is classified as healthy, needs sign-in (`invalid_grant`, revoked or refresh-token-invalid), refresh failing (at least 3 refresh failures in 6 hours), stuck disabled (disabled for 24 hours or more), or expired (expiry time passed and no later refresh).
- R11. Entering any unhealthy state posts a macOS notification naming the provider and the masked account label. While the state lasts, the notification repeats once every 24 hours, and the account shows the status in the panel and in Settings → Accounts.
- R12. The Peers area shows the same classification for each peer login, with a "Sign in on <peer>" action that starts R1.

**Duplicate logins**
- R13. When this Mac and a peer hold the same login (an identical refresh token, meaning a copied login that neither Mac has refreshed yet), the user gets a notification and an in-app warning that names the masked label on both sides. Once either Mac refreshes, the stale copy is reported by R10 as needs sign-in.
- R14. The comparison uses salted, non-reversible fingerprints made on each Mac. Refresh tokens, access tokens, management keys and API keys are never sent, logged, displayed or committed.

**Safety**
- R16. Every new secret (the peer access key) lives in the Keychain or in a 0600 file, never in UserDefaults, logs, notifications or UI text.
- R17. Development and tests never touch the running hub, real auth files or settings on either Mac. Tests use fixtures, stubs, or throwaway CLIProxyAPI instances on other ports with temporary config directories.

### Acceptance Examples

- AE1. Covers R7, R8.
  - **Given:** fallback is enabled and the tunnel is up.
  - **When:** the local proxy answers 503 `auth_unavailable` for `claude-opus-5-5`.
  - **Then:** the request is replayed to the peer and the client receives the peer's streamed answer.
  - **If instead the tunnel is down:** the client receives the local 503 body unchanged, within the local response time.
- AE2. Covers R7.
  - **Given:** the local proxy answers 400, 401 (bad client key), 500 or any 2xx.
  - **Then:** no fallback happens and the response passes through unchanged.
- AE3. Covers R10, R11.
  - **Given:** a Claude credential with `status: error` and status message "unauthorized (refresh token invalid)".
  - **Then:** one "Sign in again" notification fires, the status persists in the panel, and the notification repeats after 24 hours if the login is still broken. It does not repeat on every poll. This holds even when the login was already broken the first time the feature runs.
- AE4. Covers R13, R14.
  - **Given:** both Macs hold auth files carrying the same refresh token.
  - **Then:** the duplicate warning fires.
  - **And:** after either Mac refreshes or re-logs and the refresh tokens differ, the warning clears. If the other Mac still holds the stale token, its next refresh is classified as needs sign-in (R10).
  - **And:** at no point does a token cross SSH.

### Scope Boundaries

- Token syncing or pushing auth files between Macs is out (settled).
- Making either Mac a required hub is out (settled).
- Clients that call `127.0.0.1:8317` directly without T3's launchers get no fallback. They keep today's behavior.
- **Considered and not built:**
  - Loop protection between the two front doors. The design has no loop path, because the front door forwards to the peer's *proxy*, never the peer's front door. Building a guard would only matter if that changed.
  - Rebalancing back to local while a streamed response is in flight. Each request decides independently, so it is unnecessary.
  - Launcher verification of the front-door listener's identity. Another local account squatting on 8319 has the same exposure the hub port already has when the hub is down, which matters only on shared Macs. Revisit if multi-user Macs become a target.
  - Peer-to-peer push notifications when the peer is offline. The peer is polled when reachable, and its own T3 Proxy notifies on that Mac.

#### Deferred to Follow-Up Work

- Fallback for non-launcher clients, by moving the hub to a different port behind the front door.
- Codex device-code login (`-codex-device-login`) as a remote-login alternative that needs no callback port.

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Remote login runs `cliproxyapi -claude-login|-codex-login -no-browser` on the peer over `ssh -tt -L <cb>:127.0.0.1:<cb>`.** The remote tty makes `sshd` hang up the peer's login process when the session ends (cancel or timeout), so the peer's callback port is released. It also gives the paste prompt a terminal. Claude's callback is `localhost:54545/callback` and Codex's is `localhost:1455/auth/callback`. These are fixed in CLIProxyAPI 8.1.19, so the forward must use the same port on this Mac. The process prints `Visit the following URL to continue authentication:` followed by the URL on the next line, and after 15 seconds it accepts a pasted callback URL on stdin. That stdin is the R3 fallback. The management API's `is_webui` flow was rejected for peers because its listener redirects the browser to `127.0.0.1:<hub>/…/callback`, which is *this* Mac's hub. Governs R1–R4 (session-settled: user-approved — chosen over logging in locally and copying the auth file to the peer: the peer must get its own independent tokens).
- KTD2. **Peer fallback is a T3-owned loopback front door, not a CLIProxyAPI priority tier.** CLIProxyAPI-native fallback (an `api-keys` entry at `priority: -1` pointing at the peer) was evaluated and rejected because:
  - the only loop guard needs a `local` prefix written into every auth file plus a per-model alias list;
  - session affinity pins sessions to the peer for as long as they keep being used, unless affinity is turned off globally;
  - a dead tunnel produces HTTP 500 "connection refused" after three retry rounds instead of the local error.

  The front door keeps R6–R8 exact and changes nothing in either hub's config or auth files. Governs R6, R7, R8 (session-settled: user-directed — chosen over load-balancing to the peer or routing to it first: no dependency on the peer during normal operation).
- KTD3. **The front door is a byte-level pass-through, not an HTTP re-framer.** It works on an `NWListener` at `127.0.0.1:8319`, a fixed constant shared by T3ProxyCore and T3Connectors:
  1. It parses only the request head and buffers the request body, with a 64 MB cap and support for Content-Length or chunked bodies.
  2. It rewrites `Connection: close`, then writes the raw request to the local hub.
  3. It reads the response head.
  4. On a fallback status (KTD4), for a `POST` to an inference path (`/v1/messages`, `/v1/chat/completions`, `/v1/responses`, `/v1/completions`), it drains the small local error body. Then it replays the buffered request to the peer tunnel with the client credential replaced by the peer access key.
  5. In every other case, including WebSocket upgrades and any non-inference path, it pipes bytes through unchanged and never replays.

  This works because CLIProxyAPI peeks at the first chunk before committing headers, so selection, auth and cooldown failures arrive as plain non-2xx JSON before any body bytes. `T3LimitsServer` is not reused, because it buffers, has a 16 KB body cap and does not stream.
- KTD4. **The fallback trigger is a pure classifier over (status, first ≤64 KB of body).** It fires only on:
  - 503 with `auth_unavailable` or `auth_not_found`;
  - 429 with `model_cooldown`, or the message "are cooling down";
  - any status with `upstream_authentication_required`.

  The fixtures come from the shapes recorded in the research dossier (CLIProxyAPI `handlers_errors.go`, `selector.go`, `code_handlers.go`).

  The original local response goes back to the client in each of these cases (R8):
  - the peer is not currently reachable (KTD5);
  - the peer access key is gated (KTD8);
  - the replay fails before the first byte of a peer response head arrives, whether through a connect failure, an immediate close (as `ssh` does when the peer hub is down), a reset or a write error.

  Once a peer response head has arrived, it is returned whatever it is.
- KTD5. **Peers are reached only through `ssh` (`/usr/bin/ssh`, validated like `HubUpdate.validatedExecutable`).** The options are `BatchMode=yes`, `StrictHostKeyChecking=yes`, `ConnectTimeout=5`, `ServerAliveInterval=15`, `ServerAliveCountMax=2` and `ExitOnForwardFailure=yes`, and no secrets go in argv.
  - Remote login uses a short-lived session (KTD1).
  - Fallback uses a long-lived tunnel to a Unix socket: `ssh -N -o StreamLocalBindMask=0177 -o StreamLocalBindUnlink=yes -L <0700 dir>/peer.sock:127.0.0.1:<peerHubPort>`. A TCP port would let any local process reach the peer hub as loopback.
  - The tunnel restarts with backoff.
  - The peer counts as **reachable** only while `ssh` is running and an authenticated `GET /v1/models` probe through the socket, using the peer access key, succeeded within the last 20 s. The probe runs every 10 s with a 3 s timeout, so a half-dead tunnel stops replays within about 20 s, not the 30 s ServerAlive window.

  Both hubs stay loopback-only (`HubBootstrap.swift` forces `server.host: 127.0.0.1`). `tailscale serve` was rejected because traffic arrives on the peer as loopback, which exposes its management API to the whole tailnet. A peer's management API is never called, so there is no peer management key.
- KTD6. **A shared `AuthDirScanner` in Core reads `<auth-dir>/*.json` read-only.**
  - It decodes only `type`, `email`, `disabled`, `expired`, `last_refresh` and `refresh_token`.
  - It immediately turns `refresh_token` into `HMAC-SHA256(salt, token)` truncated to 16 hex and drops the raw value.
  - The auth dir comes from the hub config's `auth-dir`, defaulting to `~/.cli-proxy-api`.

  The same scanner feeds local health (`expired`, `disabled`, which the v8 API does not expose) and the peer report.
- KTD7. **Duplicate detection uses an ephemeral salt per comparison.**
  1. This Mac generates 32 random bytes.
  2. It sends them on the stdin of `ssh <peer> '<T3Connectors> peer-report'`.
  3. The peer returns fingerprints computed with that salt. This Mac computes its own with the same salt and compares.

  No long-lived shared secret exists, and fingerprints from different runs cannot be correlated. The refresh token, not the account id, is fingerprinted. The same account logged in separately on both Macs is the intended model (Key Decisions), and only a copied token is a problem. Token rotation means equality holds only until either Mac refreshes. After that, the stale copy fails its next refresh with `invalid_grant` and surfaces through R10's needs-sign-in state, not R13.
- KTD8. **The peer access key is a dedicated CLIProxyAPI client key minted on the receiving Mac.**
  - The user turns on "Let peers fall back to this Mac" on the receiving Mac. T3 then mints the key, adds it to that hub's client keys through the existing revision-checked client-key change (`ManagementRouting.changeClientKey` pattern), and stores it in a 0600 file under `~/Library/Application Support/T3 Proxy/`.
  - The borrowing Mac pulls it with `ssh <peer> '<T3Connectors> peer-key'` straight into its Keychain (`ConnectorCredentialStore`), so it is never displayed.
  - A file is used instead of the Keychain because Keychain reads over non-interactive SSH are unreliable. The hub config already holds client keys in plaintext, so the file adds no new exposure.
  - Turning the toggle off removes the key from the hub and deletes the file.
  - **Peer-key gate:** after the peer answers 401 or 403 to a replay or a probe, the front door records that key's digest as rejected, in the same way as `AuthGate`. It never sends that key again until a different key is pulled. This matters because the hub's 30-minute ban for a wrong key would land on the peer's own loopback.
- KTD9. **Launchers choose the front door when it is listening.** `T3Connectors launch` probes `127.0.0.1:8319` (the KTD3 constant) with a 150 ms connect timeout. It uses the front door when connected and the hub port otherwise (R15). No launcher argument or script change is needed. Older `T3Connectors` builds forward any extra argument to the client CLI, so adding one would break launches after a downgrade.
- KTD10. **Health alerts extend the pure `AlertRules.evaluate` engine.**
  - New `AlertKind` cases: `signInNeeded`, `refreshFailing`, `stuckDisabled`, `loginExpired`, `duplicateLogin` and `peerLoginUnhealthy`. Older settings decode safely, because unknown kinds are already skipped.
  - Refresh-failure counts come from the main log tail (`v8/management/observability/logs` via `ManagementClient.logsTail`), read from a cursor persisted in `AlertState`. Lines match "credential refresh failed for <provider> (<file>)" and are keyed by a hash of the file id. The `logs/errors` endpoint only lists per-request dump files, so it is not used.
  - When the tail reports logging-to-file off, refresh-failing detection is skipped. Settings → Notifications says it needs logging-to-file turned on. T3 never turns logging on itself.
  - The needs-sign-in state uses a new `signInRequired` flag that `Credential` sets at decode time. It is true only when status is `error` and the raw message matches `invalid_grant|refresh token (is )?invalid|revoked`. The raw message is still not stored. The broader `HubMessageKind.signIn` pattern also matches transient refresh timeouts.
  - The 24-hour repeat is a per-key `lastFired` timestamp in `AlertState`.
- KTD11. **The front door and the peer tunnel run in a per-user LaunchAgent, not inside the menu-bar app.**
  - `T3Connectors front-door` runs under `~/Library/LaunchAgents/dev.t3proxy.front-door.plist` with `KeepAlive`, installed and removed by the app through the injectable launchctl runner pattern (`ProxyDeckCommandRunner`).
  - Clients launched through the front door keep working when the app quits, updates or is rebuilt. That is R15 for running sessions, not only for new ones.
  - The agent stays listening whenever it is installed. With fallback off it is a plain pass-through.
  - The app writes non-secret peer settings to a 0600 `front-door.json` in `~/Library/Application Support/T3 Proxy/`. The agent reads the peer access key from the Keychain (`ConnectorCredentialStore`), as `launch` already does for the hub key.
  - The agent writes a 0600 `front-door-status.json` (tunnel state, reachable, key gated, last fallback time, all non-secret) that the app shows.

### High-Level Technical Design

Request flow with fallback (KTD2–KTD5, KTD11):

```mermaid
sequenceDiagram
  participant C as Client (t3-claude / t3-codex)
  participant F as Front door 127.0.0.1:8319 (front-door LaunchAgent, Mac A)
  participant H as Local hub 127.0.0.1:8317 (Mac A)
  participant T as SSH tunnel (Unix socket, 0700 dir)
  participant P as Peer hub 127.0.0.1:8317 (Mac B)
  C->>F: request (buffered)
  F->>H: same request
  alt status not a fallback trigger
    H-->>F: response head + stream
    F-->>C: piped unchanged
  else 503 auth_unavailable / 429 cooldown / auth required
    H-->>F: error JSON
    alt peer reachable (fresh probe) and key not gated
      F->>T: replay with peer access key
      T->>P: forwarded over SSH (Tailscale)
      P-->>C: response piped via F
    else unreachable, key gated, or replay fails before a response head
      F-->>C: local error unchanged
    end
  end
```

Health state per login (R10):

```mermaid
stateDiagram-v2
  [*] --> Healthy
  Healthy --> NeedsSignIn: invalid_grant / refresh token invalid / revoked
  Healthy --> RefreshFailing: >=3 refresh failures in 6h
  Healthy --> StuckDisabled: disabled >= 24h
  Healthy --> Expired: expired < now and no later refresh
  RefreshFailing --> NeedsSignIn: status error sign-in class
  NeedsSignIn --> Healthy: successful refresh / re-login
  RefreshFailing --> Healthy
  StuckDisabled --> Healthy: enabled
  Expired --> Healthy
```

Precedence when several states apply: NeedsSignIn, then Expired, then RefreshFailing, then StuckDisabled.

Remote login sequence (KTD1):

```mermaid
sequenceDiagram
  participant U as User (Mac A browser)
  participant A as T3 Proxy (Mac A)
  participant B as cliproxyapi -claude-login (Mac B via SSH)
  A->>B: ssh -tt -L 54545:127.0.0.1:54545 peer cliproxyapi -claude-login -no-browser
  B-->>A: "Visit the following URL..." + URL
  A->>U: open URL (host allowlisted)
  U->>A: redirect to localhost:54545/callback
  A->>B: forwarded to B's callback listener
  B-->>A: "Authentication saved to ..." then exit 0
  Note over A,B: fallback: user pastes redirect URL, A writes it to B's stdin
```

### Assumptions

- Both Macs run a T3 Proxy build that includes this work. Peer features that need `T3Connectors peer-report` or `peer-key` show "Update T3 Proxy on <peer>" when the subcommand is missing.
- The peer's `cliproxyapi` lives at `/opt/homebrew/bin/cliproxyapi`. The path is overridable per peer, because non-interactive SSH has no Homebrew PATH.
- SSH key or agent authentication to the peer already works without a password prompt, and the peer's host key is already in `known_hosts`. The user reports that `ssh imrlopez@100.104.95.70` works.
- The thresholds (3 failures in 6 hours, 24 hours disabled, a 24-hour repeat) are sensible defaults. They live in one place as constants.
- With `-no-browser`, the login banner on the peer may contact public-IP lookup services. That is CLIProxyAPI's behavior and carries no secrets.

### Open Questions

- Deferred to implementation, but it blocks the Claude half of U5 if it fails: Claude Code applies `settings.json` `env` over the process environment. Its settings precedence ranks command-line settings above user settings. The launcher therefore passes `--settings '{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:<chosen port>"}}'` when it chooses the front door. Verify this against the installed Claude CLI with a throwaway `CLAUDE_CONFIG_DIR`. If it does not take effect, stop and report (Goal Capsule stop condition). Do not rewrite the user's `settings.json`.
- Deferred to implementation: the Codex override form for the base URL at launch (`-c model_providers.<id>.base_url=…`). Confirm against the installed Codex CLI.

### Risks & Dependencies

| Risk | Mitigation |
|---|---|
| Local port 54545 or 1455 is busy on this Mac, for example from a local login in progress | `ExitOnForwardFailure=yes` fails fast. The login reruns without the forward and goes straight to the paste flow (U3), so R3 still works. |
| The tunnel is half-dead, or the peer hub is down behind a live `ssh` | The probe-based reachability in KTD5 stops replays within about 20 s. A replay that fails before a response head returns the local error (KTD4). |
| A request body is larger than the 64 MB cap | The front door rejects it with a 413 and the client sees it. Today's largest contexts are a few MB. |
| CLIProxyAPI settings that commit 200 early (`send-keepalive-before-ft`, plugin continuity waits) | Fallback never triggers on 2xx. Those requests behave exactly as today. Recorded in docs. |
| The front door adds a hop and a process | Pass-through is byte-level, with no reframing. It runs as a `KeepAlive` LaunchAgent independent of the app (KTD11), and launchers go direct when it is not listening (R15). |
| A wrong or revoked peer access key | The peer answers 401. The hub may ban the sender for 30 minutes for a wrong key, and through the tunnel that lands on the peer's loopback. The peer-key gate (KTD8) stops after the first rejection. The front door returns the local error, and Peers shows "Peer key rejected". |

### Sources & Research

- CLIProxyAPI v8.1.19 source: login flags and callback ports (`cmd/server`, `internal/auth/claude`, `internal/auth/codex`); error shapes (`handlers_errors.go:95-98`, `selector.go:159-200,386`, `handlers.go:91-117`, `code_handlers.go:245-345`); priority tiers and session affinity (evaluated for KTD2).
- Repo patterns:
  - `Sources/T3ProxyCore/HubUpdate.swift` (`HubCommandRunning`, `validatedExecutable`)
  - `Sources/T3ProxyCore/ClientConnectors.swift` (`CodexConnectorProcess` long-lived process)
  - `Sources/T3ProxyCore/T3LimitsServer.swift` (`NWListener` loopback binding)
  - `Sources/T3ProxyCore/Alerts.swift` (`AlertRules.evaluate`)
  - `Sources/T3ProxyUI/Notifier.swift`
  - `Sources/T3ProxyCore/ManagementOAuth.swift` (`authHosts` allowlist)
  - `Sources/T3ProxyCore/ManagementRouting.swift` (revision-checked client key change)
  - `Sources/T3ProxyCore/ManagementLogs.swift`
  - `Sources/T3Connectors/ConnectorMain.swift` (`launch`)
  - `Sources/T3ProxyCore/ConnectorSetup.swift` (launcher script, own-launcher refresh)
  - `Sources/T3ProxyUI/Settings/SettingsView.swift` (pane and tab structure)
  - `Tests/T3ProxyCoreTests/HubBootstrapLiveTests.swift` (gated throwaway-hub test pattern)

---

## Implementation Units

### U1. Peer model, validation and SSH runner

- **Goal:** A testable peer configuration and one audited way to run `ssh` against it.
- **Requirements:** R0, R5, R9, R16 · KTD5
- **Dependencies:** none
- **Files:**
  - `Sources/T3ProxyCore/Peers.swift` (new): `Peer`, the store and Tailscale address validation.
  - `Sources/T3ProxyCore/PeerSSH.swift` (new): argument builder, injectable runner protocol, a long-lived process handle and connection test.
  - `Tests/T3ProxyCoreTests/PeersTests.swift` (new)
- **Approach:**
  - Store peers as JSON in UserDefaults (`peers.v1`) holding non-secret fields only: id, name, host, user, `cliproxyapiPath`, `t3ConnectorsPath`, `peerHubPort`, `fallbackEnabled`. At most one peer has `fallbackEnabled` at a time, so the front door has one unambiguous target. Enabling it on one peer disables it on the others.
  - Validate host as an IPv4 address in `100.64.0.0/10`, an IPv6 address in `fd7a:115c:a1e0::/48`, or a hostname ending `.ts.net`. Validate user against `^[a-z_][a-z0-9_.-]{0,31}$`.
  - Remote commands are built from fixed argv tokens. Paths are single-quoted for the remote shell and checked against `^/[A-Za-z0-9 ._/+-]+$`.
  - The connection test runs `ssh … true`, then `'<t3ConnectorsPath>' peer-version`. It maps exit codes and stderr shapes to the R5 categories.
- **Patterns to follow:** `HubCommandRunning`, `HubCommandLimits` and `validatedExecutable` (`HubUpdate.swift`); `HubPort.isValid`.
- **Test scenarios:**
  - `100.104.95.70` is accepted.
  - `192.168.1.10`, `8.8.8.8` and `studio.local` are rejected.
  - `studio.tail1234.ts.net` is accepted.
  - A user of `imrlopez` is accepted.
  - A user of `root;rm` is rejected.
  - The built argv for a tunnel contains `-N`, `-L <socket path>:127.0.0.1:8317`, `StreamLocalBindMask=0177`, `StreamLocalBindUnlink=yes`, `BatchMode=yes`, `StrictHostKeyChecking=yes` and `ExitOnForwardFailure=yes`, and contains no key material.
  - Enabling fallback on a second peer turns it off on the first.
  - A path containing `'` or `$(` is rejected before any command is built.
  - The connection test classifies runner results: exit 255 with "Permission denied" is `sshRefused`; "Host key verification failed" is `hostKeyUnknown`; exit 127 or "unknown command" from `peer-version` is `peerT3Missing`.
  - Peers round-trip through UserDefaults, and a corrupt blob loads as empty.
- **Verification:** The peer config and SSH argv are fully covered by tests without running `ssh`.

### U2. Auth-dir scanner and peer subcommands

- **Goal:** Each Mac can describe its own logins as masked labels, health fields and salted fingerprints, locally and over SSH.
- **Requirements:** R10, R12, R13, R14, R16 · KTD6, KTD7, KTD8
- **Dependencies:** U1
- **Files:**
  - `Sources/T3ProxyCore/AuthDirScanner.swift` (new)
  - `Sources/T3ProxyCore/PeerAccessKey.swift` (new): mint, file store at 0600, remove.
  - `Sources/T3Connectors/ConnectorMain.swift`: `peer-version`, `peer-report` and `peer-key` subcommands.
  - `Tests/T3ProxyCoreTests/AuthDirScannerTests.swift` (new)
  - `Tests/T3ProxyCoreTests/PeerAccessKeyTests.swift` (new)
- **Approach:**
  - The scanner takes a directory URL and a salt. It decodes only the KTD6 fields, HMACs `refresh_token`, and never stores the raw token in its output type.
  - Labels reuse the existing email masking (`Privacy.swift`).
  - `peer-report` reads a 64-hex salt from stdin, rejects any other input, and prints a JSON array to stdout. The schema is versioned with `{"v":1,…}`.
  - `peer-report` also includes, per login, the health state the peer's own T3 Proxy last computed (U6 writes it to a 0600 `health-snapshot.json`: provider, file-name hash, state and time; no secrets). The peer view then covers every R10 state, including needs-sign-in and refresh-failing, without a cross-Mac management API call.
  - `peer-key` prints the key from the 0600 file. If the file is missing it exits 3, and if the file is not owned by the user or has mode wider than 0600 it exits 4.
- **Patterns to follow:** `ConnectorCredentialStore`; `PlanCache` file writes at 0600; `LogRedactor`.
- **Test scenarios:**
  - A fixture dir with `claude-…-a@x.com.json` (`disabled: false`, `expired` in the past, `last_refresh` earlier) reports expired, with the label masked.
  - The same refresh token with the same salt gives equal fingerprints, and a different salt gives different ones.
  - The scanner's encoded output, serialized to a string, contains no fixture token substring. Assert on `refresh_token`, `access_token` and `id_token` values.
  - Malformed JSON and non-`.json` files are skipped without failing the scan.
  - A missing dir gives an empty report.
  - `peer-report` with a non-hex or short salt exits 2 and prints nothing.
  - `peer-report` merges a fixture `health-snapshot.json` by file-name hash, and a snapshot older than 1 hour is marked stale.
  - A key file at mode 0644 is rejected by `peer-key`.
- **Verification:** The scanner and subcommands run against temp fixture dirs only. A grep of test output finds no fixture tokens.

### U3. Remote login session

- **Goal:** One action starts a provider login on the peer, opens the sign-in page locally, and reports the outcome.
- **Requirements:** R1, R2, R3, R4 · KTD1, KTD5
- **Dependencies:** U1
- **Files:**
  - `Sources/T3ProxyCore/RemoteLogin.swift` (new): state machine and output parser.
  - `Tests/T3ProxyCoreTests/RemoteLoginTests.swift` (new)
- **Approach:**
  1. Build `ssh -tt -L <cb>:127.0.0.1:<cb> … '<cliproxyapiPath>' -claude-login|-codex-login -no-browser`, with `cb` 54545 for Claude and 1455 for Codex.
  2. Stream stdout lines, stripping `\r` from the tty, and capture the line after `Visit the following URL to continue authentication:`.
  3. Validate the URL against `ManagementOAuth.authHosts` (https only) before handing it to the UI to open.
  4. Success is `Authentication saved to` or "authentication successful" followed by exit 0.
  5. `submitCallback(url)` writes the URL and a newline to stdin. It accepts only `http://localhost:<cb>/…` URLs.
  6. Cancel terminates the local `ssh`. The remote tty makes the peer's login process exit with it (KTD1).
  7. Time out after 6 minutes, because CLIProxyAPI's own timeout is 5.
  7a. When the callback forward cannot bind on this Mac (`ssh` exits before the remote command runs), rerun the login once in a new session without `-L` and go straight to the paste flow (R3).
  8. The saved path is reported as a masked label only.
  9. Raw lines, including the tty's echo of pasted input, are never logged. Only the parsed state reaches the UI.
- **Patterns to follow:** the `AddAccountPane` start/poll/paste flow (`AddAccountPane.swift`); `HubCommandExecution` streaming.
- **Test scenarios:**
  - A fake runner emits the banner, URL line, waiting line, saved line and exit 0. States go `starting → awaitingBrowser(url) → succeeded(label)`.
  - A URL on a non-allowlisted host (`https://evil.example/…`) fails without opening.
  - Exit 255 with a local forward-bind failure ("Address already in use" / "cannot listen to port") reruns without `-L` and enters the paste flow with the note "callback port 54545 is busy on this Mac; paste the redirect URL instead". A second failure ends `failed`.
  - `submitCallback("http://localhost:54545/callback?code=x&state=y")` writes to stdin. `submitCallback("https://claude.ai/…")` is rejected.
  - Cancel during `awaitingBrowser` terminates the process and ends `cancelled`.
  - A Codex login uses port 1455 and `-codex-login`.
  - Exit 0 with no success line is reported as a failure, not a success.
  - Output with `\r\n` line endings parses the same as `\n`.
  - A peer-side bind failure on the callback port (CLIProxyAPI's port-in-use error) fails with "a login is already running on <peer>; try again in a few minutes".
- **Verification:** The state machine is fully covered with a fake runner. A manual smoke run against a peer happens only in the U8 QA step, with the user's go-ahead.

### U4. Front-door forwarder and fallback classifier

- **Goal:** A loopback pass-through that serves every request locally first and replays to the peer only on R7 triggers.
- **Requirements:** R6, R7, R8, R9 · KTD2, KTD3, KTD4, KTD8
- **Dependencies:** none (it takes peer reachability, socket path and peer key as injected inputs)
- **Files:**
  - `Sources/T3ProxyCore/FallbackClassifier.swift` (new)
  - `Sources/T3ProxyCore/FrontDoor.swift` (new)
  - `Tests/T3ProxyCoreTests/FallbackClassifierTests.swift` (new)
  - `Tests/T3ProxyCoreTests/FrontDoorTests.swift` (new)
- **Approach:**
  - The listener binds 127.0.0.1 only, like `T3LimitsServer`. Each connection carries one request, with the request head capped at 64 KB.
  - Replacing the credential for the peer works on `x-api-key` and `Authorization: Bearer` only. The front door forwards to the local hub with the client's own key unchanged.
  - The peer is tried only when `peerTarget()` returns a socket and key, meaning the peer is reachable (KTD5) and the key is not gated (KTD8). Connect timeout is 2 s.
  - Only `POST` to the KTD3 inference paths is replayed.
  - Any peer failure before the first response-head byte returns the local response (KTD4).
  - A peer 401 or 403 gates the key.
  - Requests with an `Upgrade` header are piped through and never replayed.
  - Hop-by-hop headers are dropped on replay.
  - Each decision emits a redacted event (`servedLocal`, `fellBack(provider-agnostic path)`, `peerUnreachable`, `peerKeyRejected`) for the status file (KTD11). No headers or bodies are logged.
- **Execution note:** Write the classifier test-first from the dossier's recorded bodies. Prove the forwarder against two in-process `NWListener` stub servers acting as the local hub and the peer.
- **Test scenarios:**
  - Classifier:
    - The 503 `/v1/messages` `auth_unavailable` body triggers.
    - The 503 OpenAI-shape `auth_unavailable` body triggers.
    - 429 `model_cooldown` triggers.
    - 429 `rate_limit_error` "are cooling down" triggers.
    - `upstream_authentication_required` triggers.
    - 503 with an unrelated body does not trigger.
    - 429 from an upstream without the cooldown text does not trigger.
    - 400, 401, 500 and 200 do not trigger.
  - Covers AE1. The stub hub returns 503 `auth_unavailable` and the stub peer returns 200 SSE. The client receives the peer stream byte-for-byte, and the peer saw the peer key, not the client key.
  - Covers AE1. `peerTarget()` returns nil. The client receives the local 503 body unchanged, and no connection reaches the peer stub.
  - The tunnel socket is missing or refuses the connection. The client gets the local 503 within 2 s.
  - The stub tunnel accepts and then closes without sending bytes, as `ssh` does when the peer hub is down. The client gets the local 503 body unchanged.
  - The stub peer answers 401. The client gets the local 503. A second fallback-eligible request makes no connection to the peer stub.
  - A fallback-trigger response to `GET /v0/management/config` or to a non-inference path is returned unchanged and never replayed.
  - Covers AE2. The local hub returns 200 streaming SSE in chunks with delays. The client receives each chunk as it is sent, and the peer is never contacted.
  - A chunked request body of 5 MB reaches the hub intact. A 65 MB body gets 413.
  - A request with `Upgrade: websocket` is piped and never replayed.
  - The listener refuses a non-loopback bind.
- **Verification:** All forwarder tests run against in-process stubs on ephemeral ports, with no real hub.

### U5. Front-door agent, peer tunnel and launcher routing

- **Goal:** Launched clients use the front door when it is available, and it keeps serving them independently of the app, with a live, probed tunnel to the peer when fallback is on.
- **Requirements:** R6, R8, R9, R15 · KTD5, KTD8, KTD9, KTD11
- **Dependencies:** U1, U2, U4
- **Files:**
  - `Sources/T3ProxyCore/PeerTunnel.swift` (new)
  - `Sources/T3ProxyCore/FrontDoorAgent.swift` (new): agent config and status files, LaunchAgent plist and install/remove through an injectable launchctl runner.
  - `Sources/T3Connectors/ConnectorMain.swift`: `front-door` subcommand (hosts the front door and tunnel), plus the launch probe and base-URL choice.
  - `Sources/T3ProxyUI/PeersModel.swift` (new): installs the agent, writes its config, reads its status.
  - `Tests/T3ProxyCoreTests/PeerTunnelTests.swift` (new)
  - `Tests/T3ProxyCoreTests/FrontDoorAgentTests.swift` (new)
- **Approach:**
  - Inside the agent (KTD11), `PeerTunnel` owns one long-lived socket-forward `ssh` for the single fallback peer. Its state goes `down → connecting → up → reachable`, and "reachable" follows the KTD5 probe rule.
  - The tunnel restarts with exponential backoff from 5 s to 5 min, and resets immediately on network change.
  - The agent re-reads `front-door.json` when it changes and writes `front-door-status.json` on every state change.
  - The app installs the agent when proxy client setup runs or fallback is first enabled. Once installed, the agent stays as a pass-through even with fallback off. Removing the client setup removes it.
  - Pulling the peer key (`peer-key` over SSH, into the Keychain under account `peer-access:<peer-id>`) happens when fallback is turned on. Pulling a different key clears the gate.
  - Launcher: `launch` probes the fixed front port with a 150 ms connect and sets the base URL to it on success (KTD9). The Claude and Codex override mechanism follows Open Questions. The launcher script is unchanged.
- **Test scenarios:**
  - The tunnel state machine with a fake process and a fake probe: a spawn gives `up`. A successful probe gives `reachable`. No successful probe for 20 s drops back to `up` (not reachable). Process exit gives `down` and a retry after the backoff. Fallback disabled tears down with no restart.
  - The probe uses the peer access key. A 401 gates the key and stops probing until a new key is pulled.
  - The launcher base-URL choice, as a pure helper: front port listening gives 8319, and a closed front port gives 8317. The exec argv never gains extra arguments.
  - Covers R15. With the agent not listening, the launch environment points at the hub port.
  - The agent plist has `KeepAlive` and runs `T3Connectors front-door`. Install and remove issue the expected launchctl calls through the fake runner. `front-door.json` and `front-door-status.json` are written at 0600 and contain no key material.
  - Peer-key pull: exit 3 gives "turn on 'Let peers fall back to this Mac' on <peer>", and the key never appears in any error string.
- **Verification:** Unit tests pass. A gated live test (`T3_PEER_E2E=1`) runs two throwaway `cliproxyapi -config <temp>` hubs on spare ports, one with no credentials. The front door then falls back through a plain Unix-socket stand-in for the tunnel to the other hub. It follows the `HubBootstrapLiveTests` pattern and never touches 8317.

### U6. Account health rules and notifications

- **Goal:** Unhealthy local logins notify once, re-notify daily, and show a persistent status.
- **Requirements:** R10, R11 · KTD6, KTD10
- **Dependencies:** U2
- **Files:**
  - `Sources/T3ProxyCore/AccountHealth.swift` (new): pure classifier.
  - `Sources/T3ProxyCore/Alerts.swift`: new kinds, snapshot fields, `lastFired`.
  - `Sources/T3ProxyCore/Management.swift`: `Credential.signInRequired` decoded from the raw status message.
  - `Sources/T3ProxyUI/Notifier.swift`: feeds credentials, scanner and refresh-failure counts.
  - `Sources/T3ProxyUI/Settings/AccountsPane.swift`, `Sources/T3ProxyUI/Tabs.swift`: health badge and "Sign in again" action.
  - `Sources/T3ProxyUI/Settings/NotificationsPane.swift`: toggles.
  - `Tests/T3ProxyCoreTests/AccountHealthTests.swift` (new)
  - `Tests/T3ProxyCoreTests/AlertsTests.swift`
- **Approach:**
  - The classifier takes:
    - the v8 `Credential`: status, the new `signInRequired` flag (KTD10), disabled and last refresh;
    - the scanner record matched by file name: expired and disabled;
    - a refresh-failure count;
    - a first-seen-disabled time.

    It returns one state using the HTD precedence.
  - Refresh-failure lines come from the main log tail, read with a persisted cursor on the existing poll cadence (at most every 5 min), per KTD10. They are matched on message text, never on file and line number. When logging-to-file is off, refresh-failing detection is skipped and Notifications says so.
  - After each evaluation, write the 0600 `health-snapshot.json` that `peer-report` serves (U2).
  - Disabled-since times are kept in `AlertState`, keyed by the hashed account key.
  - Unlike the existing seed-silently first run, an unhealthy login found on the first evaluation is eligible for its first notification, and its `lastFired` is recorded. A login that was already broken when the feature shipped still notifies.
  - Notification bodies use masked labels and pass through `LogRedactor`.
- **Test scenarios:**
  - `status: error` with "unauthorized (refresh token invalid)" gives `needsSignIn`.
  - The message "invalid_grant" gives `needsSignIn`.
  - A status message about a refresh that timed out (contains "refresh" but not invalid_grant, revoked or refresh-token-invalid) does not give `needsSignIn`.
  - A log tail reporting logging-to-file off gives no `refreshFailing`, and the skip is surfaced.
  - 3 refresh-failure lines within 6 hours give `refreshFailing`. 2 lines, or 3 lines spread over 7 hours, give `healthy`.
  - Disabled first seen 23 hours ago gives `healthy`. 24 hours or more gives `stuckDisabled`.
  - `expired` 1 hour ago with `last_refresh` before it gives `expired`. With `last_refresh` after it, the result is `healthy`.
  - Precedence: sign-in and expired together report `needsSignIn`.
  - Covers AE3. A first evaluation that finds an already-broken login fires once and records `lastFired`, and the first evaluation after 24 hours fires again. The second evaluation with a newly broken login fires once. Further evaluations within 24 hours do not fire. The first evaluation after 24 hours fires again. Recovery clears the key.
  - Older persisted `AlertSettings` and `AlertState` without the new fields decode, and the new kinds default to on.
  - No alert title or body contains an unmasked email.
- **Verification:** The rule tests pass, and existing `AlertsTests` stay green.

### U7. Peer health and duplicate-login detection

- **Goal:** Peers shows each peer login's health. Duplicate logins across Macs raise a warning.
- **Requirements:** R12, R13, R14 · KTD7
- **Dependencies:** U1, U2, U6
- **Files:**
  - `Sources/T3ProxyCore/PeerReport.swift` (new): decode, compare, duplicate detection.
  - `Sources/T3ProxyUI/PeersModel.swift`: polls every 30 min while reachable, and on demand.
  - `Sources/T3ProxyCore/Alerts.swift`: `duplicateLogin` and `peerLoginUnhealthy` rules.
  - `Tests/T3ProxyCoreTests/PeerReportTests.swift` (new)
- **Approach:**
  1. Generate a fresh salt.
  2. Run `peer-report` with the salt on stdin and scan locally with the same salt.
  3. Match fingerprints with the same provider.
  4. Peer entries use the health state from the peer's snapshot (U2) when it is under 1 hour old. Otherwise they use the U6 classifier on the scanner fields, labeled as partial.
  5. A failed or unreachable SSH run marks the peer "unreachable at <time>" and raises no alerts. Stale results are kept and labeled with their time.
  6. Discard the salt after the comparison.
- **Test scenarios:**
  - Covers AE4. Local and peer reports share one fingerprint for a Claude login, which gives one duplicate with both masked labels. After the peer fingerprint changes, there are no duplicates, and the alert key clears.
  - The same fingerprint under different providers is not a duplicate.
  - A peer report with `v` other than 1 gives "Update T3 Proxy on <peer>".
  - A peer entry whose snapshot says `needsSignIn` gives `peerLoginUnhealthy` with the peer name in the alert.
  - A peer entry with no fresh snapshot, with expired in the past and no later refresh, gives `peerLoginUnhealthy` and is labeled partial.
  - An SSH failure leaves the last report and marks it stale, with no new alerts.
  - The salt sent on stdin is 64 hex characters, differs on each run, and never appears in argv.
- **Verification:** The comparison and rules are covered with fixture reports, with no SSH.

### U8. Peers settings UI and remote-login entry points

- **Goal:** One place to add a peer, test it, toggle fallback both ways, sign in on the peer, and see peer health.
- **Requirements:** R0, R1–R5, R12, R13 · KTD8
- **Dependencies:** U1–U7
- **Files:**
  - `Sources/T3ProxyUI/Settings/PeersPane.swift` (new)
  - `Sources/T3ProxyUI/Settings/SettingsView.swift`: a `.peers` pane under the CLIProxyAPI tab.
  - `Sources/T3ProxyUI/Settings/AddAccountPane.swift`: target picker ("This Mac" / peers).
  - `Sources/T3ProxyUI/PeersModel.swift`
  - `Tests/T3ProxyUITests/SettingsNavigationTests.swift`
  - `Tests/T3ProxyUITests/PeersModelTests.swift` (new)
- **Approach:**
  - Native Settings layout per the user's macOS UI preference: Form sections, a Table for peer logins and segmented controls.
  - A "This Mac as a fallback" section, above the peer list, holds the "Let peers fall back to this Mac" toggle with a one-line explanation. The toggle mints and registers the peer access key (KTD8) through the local management client, and turning it off revokes the key.
  - Each peer's section holds "Borrow <peer>'s proxy when my accounts are unavailable". Turning it on pulls the key and writes the agent config. A failed pull shows the instruction inline and reverts the toggle.
  - A fallback status row per peer, read from the agent's status file: Off, Connecting, Reachable, Unreachable (retrying), or Peer key rejected, plus the last fallback time.
  - The peer login table shows provider, masked label, health and duplicate badge, with a "Sign in on <peer>" button that drives `RemoteLogin`.
  - Remote login reuses the AddAccountPane progress UI, including the "Browser didn't return?" paste field, which routes to `submitCallback`.
- **Test scenarios:**
  - Settings navigation maps `.peers` to the CLIProxyAPI tab.
  - `PeersModel` with a fake runner: adding an invalid host shows the validation error and saves nothing. Test connection maps each U1 category to its message. Enabling fallback with `peer-key` exit 3 shows the peer-side instruction and does not start a tunnel.
  - The model never exposes the peer key, through any published property or `description`.
  - The status row maps each agent status-file state to its message, and a failed key pull reverts the borrow toggle.
- **Verification:**
  - UI model tests pass.
  - Visual QA: build the app and walk the Peers pane against a fake peer (`localhost` is rejected by validation, so QA uses the injected runner or a debug fixture build).
  - QA against the real Studio is limited to "Test connection" and "Sign in on peer", and only with the user's go-ahead, since a login writes a new credential on the Studio.

### U9. Documentation

- **Goal:** Users understand the multi-Mac model and the new safety promises.
- **Requirements:** R9, R14, R16
- **Dependencies:** U1–U8
- **Files:**
  - `README.md`: Privacy and safety section and a "Two Macs" section.
  - `docs/MULTI-MAC.md` (new)
  - `CHANGELOG.md`: an unreleased entry.
- **Approach:**
  - Document separate logins per Mac and why copied auth files break.
  - Document peer setup, the front door and which clients get fallback.
  - Document that peer traffic is SSH-over-Tailscale only, with no token crossing machines.
  - Document the peer access key file and how to revoke it.
- **Test expectation:** none -- documentation only.
- **Verification:** The docs match shipped behavior and name the UI paths.

---

## Verification Contract

| Gate | Command / method | Applies to |
|---|---|---|
| Unit and integration tests | `swift test` (about 35 s cold; all suites must stay green) | U1–U8 |
| Live fallback test | `T3_PEER_E2E=1 swift test --filter PeerFallbackLive`: two throwaway `cliproxyapi -config <temp>` hubs on spare ports with temp auth dirs | U4, U5 |
| App build | `./build.sh` produces `T3 Proxy.app` with `T3Connectors` containing the new subcommands | U2, U5, U8 |
| Secret hygiene | Tests assert that fixture tokens never appear in scanner output, alert text, errors or argv. Review greps the diff for logging of headers or bodies. | U2, U4, U6, U7 |
| Native UI QA | Launch the built app and inspect the Peers pane, the Accounts health badges and a sample notification from fixtures. Do not restart or reconfigure the live hub. | U6, U8 |

## Definition of Done

- Every R-ID is implemented and covered by at least one test or the U8 QA walk.
- `swift test` is green. The gated live fallback test passes locally when enabled.
- During development, no code path writes to `~/.cli-proxy-api`, `/opt/homebrew/etc/cliproxyapi.conf`, port 8317's config, or either Mac's real settings (R17).
- No token, management key, client key or peer access key appears in logs, notifications, UI text, argv or committed files.
- README, `docs/MULTI-MAC.md` and CHANGELOG are updated.
- Abandoned-approach code and debug scaffolding are removed from the diff.
