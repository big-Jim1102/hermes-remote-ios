# Hermes Remote (iOS)

A small SwiftUI app for controlling a [Hermes Agent](https://github.com/NousResearch/hermes-agent) that runs on your own PC.

- Streaming chat with live tool activity
- Approve / deny risky commands from the phone
- Chat list and history (API-server sessions)
- Stop a running turn

## Security model

The IPA contains **no** server address, keys or tokens. You pair it with your own PC by scanning a QR code that the PC shows. Each request has to pass four checks:

1. **App lock:** Face ID, Touch ID or the phone passcode every time the app opens.
2. **Cloudflare Access service token:** Cloudflare's edge blocks any request without it before it reaches the PC.
3. **Hermes `API_SERVER_KEY`:** Hermes itself checks the bearer key.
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
- `cloudflared` tunnel `hermes` sends `hermes.dttech.ca` → `127.0.0.1:8642`, with a Cloudflare Access app (service-token policy) in front of it.
