# Using T3 Proxy on two Macs

T3 Proxy and CLIProxyAPI run on each Mac independently. Neither Mac depends on the other. They can help each other when one Mac's logins stop working, and T3 Proxy tells you when a login dies.

## Give each Mac its own logins

Do not copy auth files from `~/.cli-proxy-api` between Macs. Claude and Codex issue a new refresh token on every refresh, so when two Macs hold the same login, the second one to refresh gets `invalid_grant`. Its proxy then answers `503 auth_unavailable`.

Sign in separately on each Mac instead. The same Claude or Codex account can be signed in on both; each Mac just needs its own tokens. T3 Proxy warns you when both Macs hold the same copied token (see "Login health" below).

## Add your other Mac as a peer

1. Make sure both Macs are on Tailscale and that `ssh <user>@<tailscale address>` works from this Mac without a password prompt. Key or agent login must work, and the host key must already be trusted.
2. Install the same version of T3 Proxy on both Macs.
3. Open **Settings → CLIProxyAPI → Peers → Add Peer**. Enter a name, the peer's Tailscale address (`100.x.y.z`, a `fd7a:115c:a1e0::` address or a `*.ts.net` name) and the SSH user. Other addresses are rejected.
4. Click **Test connection**.

All peer traffic goes over SSH to that address. Both hubs keep listening on 127.0.0.1 only.

## Sign in on the peer from here

On the peer's row, click **Sign in on <peer>**, or choose the peer under **Sign in on** in Add Account, then pick Claude or Codex. T3 Proxy runs CLIProxyAPI's own login on the peer over SSH. It forwards the sign-in callback port (54545 for Claude, 1455 for Codex) to this Mac and opens the sign-in page in your browser. The new login is written on the peer, which gets its own independent tokens.

If the browser doesn't return to the app, use **Browser didn't return?** and paste the address from the browser's address bar. The same path is used automatically when the callback port is busy on this Mac.

## Fall back to the peer when your accounts are unavailable

1. On the Mac that will help (the lender), turn on **Let peers fall back to this Mac**. This creates a dedicated client key for peers and adds it to that Mac's hub. The key is stored in `~/Library/Application Support/T3 Proxy/peer-access-key` with permissions 0600.
2. On the Mac that will borrow, turn on **Borrow <peer>'s proxy when my accounts are unavailable** in that peer's section. T3 Proxy fetches the key over SSH straight into the Keychain without showing it.

Every request still goes to this Mac's own hub first. It is retried on the peer only when the local hub answers that no local account can serve it: `auth_unavailable`, every account cooling down, or a sign-in the provider rejected. If the peer can't be reached, you get the local error immediately.

This works for Claude Proxy and Codex Proxy clients started through T3 Proxy's launchers, including T3 Code's providers. The launchers carry the hub key themselves, so a headless peer keeps answering after an update without a Keychain prompt. After the first update to a version with this behavior, answer T3 Proxy's own Keychain prompt once on each Mac, or use **Replace Key**, so it can write the key in ([details](connectors.md#launchers-and-the-hub-key)). They go through a small front door on `127.0.0.1:8319`, which runs as a LaunchAgent (`dev.t3proxy.front-door`). The front door keeps working when the app quits or updates. If it isn't running, the launchers go straight to the hub. Clients that call `127.0.0.1:8317` directly don't get fallback.

To stop lending, turn **Let peers fall back to this Mac** off. That removes the key from the hub and deletes the file. A borrowing Mac whose key is rejected stops sending it and shows **Peer key rejected**.

## Login health

T3 Proxy checks every login on this Mac and shows its health in the panel and in Settings → Accounts. You also get a macOS notification, repeated once a day while the problem lasts, when a login:

- needs signing in again (`invalid_grant`, revoked, or refresh token invalid);
- has failed to refresh at least 3 times in 6 hours (this needs CLIProxyAPI's logging-to-file turned on);
- has been disabled for 24 hours or more; or
- has expired with no refresh since.

The Peers pane shows the same health for the peer's logins, using the health the peer's own T3 Proxy last worked out.

**Copied login warning.** When both Macs hold the same refresh token, you get a warning that names the masked login on both sides. The check compares salted fingerprints: each comparison uses a fresh random salt sent over SSH, and no token ever leaves its Mac. Sign in again on one of the Macs to fix it. Once either Mac refreshes, the stale copy shows up as **needs sign-in** instead.
