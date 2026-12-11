---
title: Embed Hub Key in Launcher Wrappers - Plan
type: feat
date: 2026-12-11
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Embed Hub Key in Launcher Wrappers - Plan

## Goal Capsule

- **Objective:** Codex Proxy and Claude Proxy start in T3 Code on every Mac, including remote and headless ones, without anyone clicking a Keychain prompt after an app update.
- **Means:** T3 Proxy writes the hub inference key into its own launcher wrappers as a shell-quoted `export` line. It rewrites them atomically whenever the key changes and at app launch (KTD1, KTD2, KTD3).
- **Authority:** Product behavior: Requirements (R-IDs) win. Implementation mechanism: KTDs win within those R-IDs. Units override neither.
- **Execution profile:** One PR on `feat/embed-hub-key-wrappers`. Swift package, swift-testing, `swift test`. Tests use temp-dir fixtures only; nothing touches the real `~/.claude-proxy`, `~/.codex-proxy` or the real Keychain item.
- **Stop conditions:** Stop and report if a rewrite cannot keep the file private for its whole lifetime (temp file created 0700 before any key byte is written). Also stop if any path would log, print or surface the key.
- **Finishing:** `ce-work` implements and verifies. Merging stays with the user. No release.

---

## Product Contract

### Summary

T3 Proxy's launchers `~/.claude-proxy/t3-claude` and `~/.codex-proxy/t3-codex` gain an `export ANTHROPIC_AUTH_TOKEN=…` or `export CLIPROXY_API_KEY=…` line carrying the hub inference key. T3Connectors then finds the key in its environment and never reads the Keychain at launch. The app keeps these lines in step with the Keychain: it rewrites them when the key is created, replaced, saved by hand, removed, and when the app starts. Wrappers that a user edited by hand to add the same export line stay recognized as T3 Proxy's own.

### Problem Frame

The app is ad-hoc signed, so each update gives `T3Connectors` a new signature. The Keychain item's ACL then asks "allow access" the next time the launcher reads it. On a remote or headless Mac (DevTeam's Mac Studio, Dec 11) nobody can click the prompt. The launcher hangs, and T3 Code shows Claude Proxy and Codex Proxy as "Unavailable · Timed out". Adding the export line by hand fixed the Studio, but the next Set Up Providers run would either drop the line or refuse the file as user-owned.

### Requirements

**Wrapper content**

- R1. When a hub key is saved, each launcher carries `export <VAR>=<key>` before its `exec` line, with `<VAR>` = `ANTHROPIC_AUTH_TOKEN` for claude and `CLIPROXY_API_KEY` for codex, and the key single-quoted so any byte sequence round-trips through `/bin/sh`.
- R2. When no hub key is saved, the launcher is today's two-line script with no export line.

**File safety**

- R3. A launcher holding a key is mode 0700. It is written to a temp file created 0700 in the same folder and renamed into place, so no reader ever sees a partial file or a key at wider permissions.
- R4. The launcher's folder (`~/.claude-proxy`, `~/.codex-proxy`) is not group- or world-accessible after a key-bearing write.

**Keeping the key current**

- R5. The launchers are rewritten after every hub-key change the app makes: Create Key, Replace Key, the automatic ensure/provision path, Save Inference Key, and a provision rollback that restores or removes the previous key.
- R6. The launchers are rewritten at app launch, so an update or a key changed while the app was not running is picked up.
- R7. A Keychain read that fails (denied, locked, prompt not answered) changes nothing on disk. Only a confirmed "no item" removes the export line.

**Ownership recognition**

- R8. Setup and the T3 Code checks treat three shapes as T3 Proxy's launcher: the old two-line script, the new script with T3 Proxy's export line, and a two-line script with an export line for the kind's key variable added by hand. Anything else stays user-owned and is never overwritten.

**Launch behavior and secrecy**

- R9. T3Connectors keeps its order: a non-empty ambient env var wins, then the Keychain item.
- R10. The key never appears in logs, UI messages, error text or diagnostics. Diagnostics compare keys by digest only.

**Docs and tests**

- R11. Docs state where the key now lives and the trade-off: it is a local-only client key that already sits in plain text in CLIProxyAPI's `config.yaml`.
- R12. Tests cover script generation (with and without key, hostile quoting), the three recognizer shapes plus rejections, file and folder permissions, and the unreadable-Keychain case.

### Key Decisions

- **Key in the wrapper, not only the Keychain.** (session-settled: user-directed — chosen over keychain-only lookup at launch: the ACL prompt hangs headless Macs after every ad-hoc-signed update.) Governs R1, R2, R9.
- **Atomic private write.** (session-settled: user-directed — chosen over write-then-chmod: no window where the key is readable.) Governs R3, R4.
- **Rewrite on every key change and at launch.** (session-settled: user-directed — chosen over writing only at initial setup: wrappers must never hold a stale key.) Governs R5, R6.
- **Tolerant recognizer.** (session-settled: user-directed — chosen over a strict new-format match: a strict match would orphan the Studio's hand-edited wrappers.) Governs R8.
- **Keychain fallback stays.** (session-settled: user-directed — chosen over removing it: wrappers written before this change still work.) Governs R9.
- **No key in output.** (session-settled: user-directed — chosen over showing raw values: secret hygiene.) Governs R10.

### Scope Boundaries

- Not building: a new UI for viewing launcher contents. Nothing displays them today, so redaction is satisfied by never adding such a path. A display added later must go through the digest path in KTD6.
- Not building: removal of the Keychain item or a "Delete Key" button. No delete UI exists. The only removal is the provision rollback, which R5 covers.
- Not changing: `T3Connectors launch` argument parsing or routing (`LaunchRouting`).
- Considered, not built: re-signing or ACL repair for the Keychain item. It would not help a Mac where nobody can click a prompt. Revisit if Developer ID signing lands.
- Considered, not built: backups of key-bearing launchers. Backups would leave stale keys on disk. Our own launchers hold at most one literal export line, which sync overwrites with the Keychain key anyway, so they are replaced without a backup (KTD5).

---

## Planning Contract

### Key Technical Decisions

- KTD1. **One shared launcher module in T3ProxyCore.** A new `ManagedLauncher` (file `Sources/T3ProxyCore/ManagedLauncher.swift`) owns: the env-var name per kind, script rendering, shell quoting, parsing an existing script into `{exec line, exported key?}`, and the ownership check. `ConnectorSetup` and `T3CodeLocal` both call it, so the three recognizer shapes are defined once. Instantiates R1, R2, R8 (session-settled: user-directed — chosen over a strict new-format match: a strict match would orphan hand-edited wrappers).
- KTD2. **Sync rewrites only existing, recognized launchers and keeps their `exec` line.** `ManagedLauncher.sync(home:key:)` reads each launcher, and if it is ours, re-renders shebang + optional export + the same `exec` line. It writes when bytes differ, or when the rendered script carries a key and the file is not mode 0700. It never creates a launcher; creation stays with `ConnectorSetup.install`. Keeping the exec line means sync needs no app path, CLI paths or hub port, so it works at launch before the hub is checked. Instantiates R5, R6.
- KTD3. **Tri-state key read, and one accepted key shape.** Sync and install take a key state of `present(String)`, `absent` or `unreadable`. `HubInferenceKey` gains a read that maps only `errSecItemNotFound` to `absent`. A thrown error, an empty token, or a key that is not embeddable maps to `unreadable`. Embeddable means non-empty, no newline, CR or NUL, and short enough that the rendered script stays under the recognizer's 4 KiB guard; `ManagedLauncher` owns that check. `unreadable` never changes a launcher's export line. `HubInferenceKey.load()` keeps its current nil-for-both behavior for existing callers. Instantiates R7.
- KTD4. **Writes reuse `ConnectorFiles.write`, run one at a time, and enforce permissions.**
  1. `ConnectorFiles.write` already creates the temp file with `O_CREAT|O_EXCL|O_NOFOLLOW` at the target mode, fsyncs, and renames. Add an `fchmod` to the exact mode before writing so the umask cannot strip the exec bit.
  2. When the rendered script carries a key, clear group and other bits on the launcher's folder whenever any are set, before the byte comparison, so an unchanged launcher still gets a private folder. The folder must be a real directory, not a symlink, per the existing `checked` walk.
  3. All app-side syncs go through one serial executor in `ProxySetupStatus`. Each run reads the key state at its start, so the last sync requested is the last written and a rollback cannot be overwritten by an older read.
  4. Sync takes `~/.t3-proxy-setup.lock` with `LOCK_NB`, like `install`. If the lock is held, install is running; sync skips, because `installProxyProviders` ends with `refresh()`, which syncs again. Install never fails because a sync holds the lock.

  Instantiates R3, R4.
- KTD5. **`install` writes the key too, and skips backups for our own launchers.** `ConnectorSetup` gains a key-state parameter (KTD3), not an optional string. `installProxyProviders` reads the key state and passes it, and `install` renders through `ManagedLauncher`. On `unreadable`, install keeps the export line the existing own launcher already has (from `ManagedLauncher` parse) and writes no export only for a launcher that has none. When the existing launcher is already ours, no `t3-backup-*` copy is written for it. Instantiates R7 for the setup path.
- KTD6. **Diagnostics use the launcher's own export.** In `T3CodeLocal.inspect`, for a managed launcher the digest comes from the key exported in the launcher when present, since that is what the client actually sees. Otherwise it falls back to the Keychain key. The key source text names the location ("hub key in T3 Proxy's launcher" or "...Keychain"), never the value. Instantiates R10.
- KTD7. **One hook point: `ProxySetupStatus.refresh()`.** It already runs at launch and reads the Keychain there. Every hub-key change already ends in it:
  - `generateHubKey` and `saveHubKey` call `refreshKeyState()`, which calls `refresh()`, on success and on the provision-rollback error path.
  - `ensureKey` calls `refresh()` before returning, whatever provision did.
  - `installProxyProviders` calls `refresh()` at the end, after `ensureKey`.

  `refresh()` enqueues one sync on the serial executor (KTD4) and does not wait for it. No other call site runs sync. Instantiates R5, R6.

### High-Level Technical Design

Launcher recognition (directional):

```text
lines = text split on "\n", empty lines dropped; size < 4 KiB; UTF-8
ours(kind) when:
  lines.first == "#!/bin/sh"
  lines.last starts with "exec '" and contains "/T3Connectors' launch <kind> "
  middle line count <= 1
  the middle line is "export <VAR(kind)>=" followed by exactly one literal value:
    single-quoted, with '\'' as the only escape
    or double-quoted, containing no $ ` \
    or bare, containing no whitespace and no shell metacharacter ($ ` \ ; & | < > ( ) ' " *)
  nothing may follow the value on that line
decoded value = what /bin/sh would assign for that literal
```

A middle line with a command substitution, a trailing command, or any other shell construct is user-owned.

Sync flow:

```mermaid
flowchart TB
  A[refresh: launch or key change] --> Q[Serial executor]
  Q --> B[Read key state]
  B -->|unreadable| Z[Stop: no file touched]
  B -->|present or absent| C{Setup lock free?}
  C -->|no: install running| Y[Skip: install's refresh syncs again]
  C -->|yes| D{Launcher exists and is ours?}
  D -->|no| E[Skip this kind]
  D -->|yes| F[Render shebang + optional export + same exec line]
  F --> H[If key present: tighten folder]
  H --> G{Bytes differ, or key present and mode not 0700?}
  G -->|no| E
  G -->|yes| I[Temp file 0700, fsync, rename]
```

### Assumptions

- The app's own Keychain read at launch is not new exposure: `ProxySetupStatus.refresh()` already calls `HubInferenceKey.exists` at launch. When that read is denied or unanswered, R7 makes sync a no-op and the wrapper keeps the last key it had.
- On a Mac whose launchers have no export line yet, the first update to this version still meets the app's own Keychain prompt, because the app is ad-hoc signed too. The launchers gain the key after one launch where that read succeeds (the prompt answered once, or Replace Key used). Macs already fixed by hand keep working, since R8 recognizes their wrappers and `unreadable` leaves the export line in place.
- A hand-edited wrapper's export line is replaced by T3 Proxy's own on the next readable sync. If its value differed from the Keychain key, the Keychain key wins.
- One literal export line at most is accepted as ours. A wrapper with two export lines, comments, a command substitution, or other commands is user-owned.

### Risks

- **Key on disk.** The key is now in two plain-text files. They are 0700 in 0700 folders under the user's home, and the same key already sits in CLIProxyAPI's `config.yaml`. Accepted per R11.
- **Stale key after a rotation while the app is unable to read the Keychain.** The wrapper keeps the old key, which the hub still accepts (rotation keeps older keys in the hub's list). Self-heals on the next readable launch.

---

## Implementation Units

### U1. ManagedLauncher: render, parse, recognize

- **Goal:** One place that knows the launcher format.
- **Requirements:** R1, R2, R8 (KTD1).
- **Dependencies:** none.
- **Files:** `Sources/T3ProxyCore/ManagedLauncher.swift` (new), `Tests/T3ProxyCoreTests/ManagedLauncherTests.swift` (new).
- **Approach:**
  1. Move the single-quote helper out of `ConnectorSetup.install` into this type.
  2. Embeddable check per KTD3.
  3. Render: shebang, export line only for an embeddable key, exec line, trailing newline.
  4. Parse: returns the exec line and the decoded exported key for an owned script, nil otherwise. Accepted value forms and decoding follow the recognition sketch in High-Level Technical Design.
- **Patterns to follow:** `ConnectorSetup.isOwnLauncher` size and UTF-8 guards; `T3CodeLocal.launcherExport` for line handling.
- **Test scenarios:**
  - Render with no key gives exactly today's two-line script for each kind.
  - Render with key `sk-abc` gives three lines, export line for the right variable per kind.
  - Key containing `'`, `$`, backtick, `"`, spaces and `;` round-trips: run the rendered export line through `/bin/sh` with a synthetic key, compare the assigned value to the expected bytes inside the test, and report only pass or fail.
  - Keys containing newline, CR or NUL, and a key long enough to push the script past 4 KiB, are not embeddable.
  - Parse accepts the old two-line script, the new script, and a two-line script with a hand-added `export CLIPROXY_API_KEY=x` (bare) or `export ANTHROPIC_AUTH_TOKEN="x"` (double-quoted) line, and decodes both values to `x`.
  - Parse rejects: wrong kind in exec, export of a different variable, two export lines, an extra command line, a missing shebang, a file over 4 KiB.
  - Parse rejects a middle line with a command or trailing command: `export ANTHROPIC_AUTH_TOKEN="$(cat f)"`, `export CLIPROXY_API_KEY=x; echo hi`, `export CLIPROXY_API_KEY=x && curl y`.
- **Verification:** all scenarios pass; parse(render(k)) returns k for every embeddable key in the quoting set.

### U2. Tri-state key read and private atomic write

- **Goal:** Know when the key is truly absent, and write key-bearing files safely.
- **Requirements:** R3, R4, R7 (KTD3, KTD4).
- **Dependencies:** none.
- **Files:** `Sources/T3ProxyCore/HubInferenceKey.swift`, `Sources/T3ProxyCore/ConnectorFiles.swift`, `Tests/T3ProxyCoreTests/ManagedLauncherTests.swift`.
- **Approach:**
  1. Add the key-state enum and a read that returns it; the Keychain call is injectable for tests.
  2. In `ConnectorFiles.write`, `fchmod` the temp descriptor to the requested mode before writing bytes.
- **Test scenarios:**
  - Writing with mode 0o700 under a process umask of 0o077 yields a 0700 file.
  - The temp file never exists after a successful write; a failed rename leaves the target unchanged.
  - Key read maps not-found to absent, and an empty token, a non-embeddable key or a thrown storage error to unreadable.
- **Verification:** scenarios pass; existing `ConnectorSetupTests` still pass.

### U3. Sync and setup integration

- **Goal:** Launchers follow the Keychain key.
- **Requirements:** R1–R8 (KTD2, KTD4, KTD5).
- **Dependencies:** U1, U2.
- **Files:** `Sources/T3ProxyCore/ManagedLauncher.swift`, `Sources/T3ProxyCore/ConnectorSetup.swift`, `Tests/T3ProxyCoreTests/ManagedLauncherSetupTests.swift`.
- **Approach:**
  1. `sync(home:key:)` per the flow in High-Level Technical Design; returns the paths it changed.
  2. `ConnectorSetup` takes the key state (KTD5), renders through `ManagedLauncher`, uses `ManagedLauncher` for ownership, and skips the backup when replacing its own launcher.
  3. Tighten the folder mode inside the existing commit loop for launcher writes that carry a key.
- **Test scenarios:**
  - Install with a key writes both launchers with the export line, mode 0700, folders without group/other bits (folder pre-created 0755 to prove tightening).
  - Install with absent matches today's output; a second install is a no-op.
  - Install with unreadable over a launcher that exports `sk-x` leaves its export line byte-identical.
  - Install over a hand-edited Studio-style wrapper succeeds and replaces it; install over a truly custom wrapper still throws `conflict` (existing `keepsAHandWrittenLauncher`).
  - Sync with a new key rewrites both; sync with the same key changes nothing; sync with absent removes the export line; sync with unreadable leaves both files byte-identical.
  - Sync with the same key over a launcher whose bytes already match, mode 0755 in a 0755 folder, ends with the file 0700 and the folder without group/other bits.
  - Sync while the setup lock is held changes nothing and returns without error.
  - Sync keeps the existing exec line (another app path, another port) unchanged.
  - Sync skips a missing launcher and a user-owned launcher.
  - No `t3-backup-*` file appears next to a replaced own launcher.
- **Verification:** scenarios pass in temp-dir fixtures.

### U4. App hooks

- **Goal:** Every key change and every launch runs sync.
- **Requirements:** R5, R6, R7 (KTD7).
- **Dependencies:** U3.
- **Files:** `Sources/T3ProxyUI/GettingStarted.swift`, `Sources/T3ProxyUI/Settings/ServiceConnectionsPane.swift`.
- **Approach:**
  1. `ProxySetupStatus` gets the serial sync executor (KTD4); `refresh()` enqueues one sync on it at utility priority, per KTD7.
  2. `installProxyProviders` reads the key state and passes it into `ConnectorSetup`.
  3. `saveHubKey` trims surrounding whitespace and newlines, then rejects a value that is still not embeddable with a message that does not echo it.
  4. Update UI copy that says existing launchers keep their old key: the "Use an existing hub key" caption and the Create/Replace Key messages now say running sessions keep their key and new sessions use the new one.
- **Test expectation:** none -- thin SwiftUI glue over U3; covered by U3 tests and a manual run of the built app.
- **Verification:** build succeeds. In a built app, Replace Key changes both wrappers: confirm by comparing a SHA-256 digest of each wrapper's exported value before and after, and `stat` modes, never by printing file contents or the environment. No message contains the key.

### U5. Diagnostics by digest

- **Goal:** T3 Code checks see the key the launcher actually exports.
- **Requirements:** R8, R10 (KTD6).
- **Dependencies:** U1.
- **Files:** `Sources/T3ProxyCore/T3CodeLocal.swift`, `Tests/T3ProxyCoreTests/T3CodeLocalTests.swift`.
- **Approach:** `isManagedLauncher` delegates to `ManagedLauncher`. `withManagedKey` takes the launcher's exported key when present, else the Keychain key, and stores only the digest.
- **Test scenarios:**
  - `isManagedLauncher` is true for old, new and hand-edited shapes and false for a custom wrapper.
  - A managed launcher exporting `sk-a` with Keychain `sk-b` reports the digest of `sk-a` and a source naming the launcher.
  - A managed launcher without an export reports the Keychain digest.
  - No `keySource` string contains the key.
- **Verification:** scenarios pass; existing `T3CodeLocalTests` and `ProxyProvidersInstalledTests` pass.

### U6. Docs

- **Goal:** Users know where the key lives and why.
- **Requirements:** R11.
- **Dependencies:** U3.
- **Files:** `docs/connectors.md`, `docs/MULTI-MAC.md`, `README.md`.
- **Approach:** In `docs/connectors.md` add a short "Launchers and the hub key" section. `docs/MULTI-MAC.md` gets one line noting launchers no longer need Keychain access, so a headless peer keeps working after updates, plus the one-time step from Assumptions: answer the app's Keychain prompt once (or use Replace Key) after the first update to this version. In `README.md`, replace "New launchers need a hub API key saved separately in Keychain; existing launchers keep their authentication."
- **Test expectation:** none -- documentation only.
- **Verification:** the trade-off line is present and matches R11.

---

## Verification Contract

| Gate | Command or check | Applies to |
|---|---|---|
| Unit tests | `swift test` | U1, U2, U3, U5 |
| App build | `./build.sh` (runs `swift test`, builds and ad-hoc signs `dist/T3 Proxy.app`) | all |
| Secret scan | grep the diff for any `print`, `Logger`, `os_log` or message string that interpolates a key value | U3, U4, U5 |
| Manual | In a temp `HOME`, render a wrapper with a synthetic key and run the built `T3Connectors launch` through it with a stub binary. The stub compares the received variable to the expected value and prints only pass or fail. Confirm no Keychain prompt appears. Never use the real key or dump the environment | U3 |

## Definition of Done

- All R1–R12 hold and each U-ID's verification passes.
- `swift test` and `./build.sh` succeed.
- No code path writes the key to a log, message, error or diagnostic field.
- No dead or experimental code left from abandoned approaches.
