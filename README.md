# Hermes Remote (iOS)

A small SwiftUI app for controlling a [Hermes Agent](https://github.com/NousResearch/hermes-agent) that runs on your own PC.

- **Same chats as Hermes Desktop:** open any desktop, terminal or phone chat and keep going. The phone attaches to the live session (the protocol Desktop uses), so both devices stay in sync.
- Streaming replies with live tool activity
- Approve or deny risky commands, and answer Hermes's questions from the phone
- Stop a running turn
- New chats started on the phone show up in the Desktop sidebar
- Per-chat model picker (every provider you've set up), thinking effort, fast mode and YOLO
- Approvals mode and personality, plus context and token usage
- Rename, compress, branch, archive or delete a chat
- Steer Hermes mid-reply without stopping it

## Security model

The IPA contains **no** server address, keys or tokens. You pair it with your own PC by scanning a QR code that the PC shows. Each request has to pass four checks:

1. **App lock:** Face ID, Touch ID or the phone passcode every time the app opens.
2. **Cloudflare Access service token:** Cloudflare's edge blocks any request without it before it reaches the PC.
3. **Hermes credentials:** `API_SERVER_KEY` for the REST API, and the deployment session token (`HERMES_DASHBOARD_SESSION_TOKEN`) for the live socket. Hermes checks both itself.
4. **HTTPS only:** the app refuses non-`https://` servers. Credentials stay in the Keychain with `WhenUnlockedThisDeviceOnly`, so they never sync to iCloud or restore onto another device.

Without your own PC's tokens, the app can't connect to anything.

## Install

1. In SideStore, add the source `https://raw.githubusercontent.com/big-Jim1102/hermes-remote-ios/main/source.json`. You can also download `HermesRemote.ipa` from Releases and open it in SideStore.
2. On the PC, run `hermes-remote-pair` and scan the QR code from the app.

## Build (Linux, no Mac)

You need [xtool](https://xtool.sh) and Swift 6.4.

```sh
xtool dev build            # compile
xtool dev                  # build + install + launch on a USB-connected iPhone
scripts/release.sh 1.0.1 "notes"   # unsigned IPA → GitHub release + SideStore source
```

## PC side

- Hermes API server on `127.0.0.1:8642`, turned on by `API_SERVER_KEY` in `~/.hermes/.env`.
- Gateway Webapp listener on `127.0.0.1:9120` (`webapp.enabled`, `webapp.public_url: https://hermes.dttech.ca`), gated by `HERMES_DASHBOARD_SESSION_TOKEN`. Only `/api/ws` is routed to it, and the Webapp UI isn't built or reachable.
- `cloudflared` tunnel `hermes`: `hermes.dttech.ca/api/ws` → `127.0.0.1:9120`, and everything else → `127.0.0.1:8642`. A Cloudflare Access app (service-token policy) sits in front, and cloudflared checks the Access JWT too.
