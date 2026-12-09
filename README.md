# AIO HUB PSM VPN — Windows

Windows desktop app for AIO HUB PSM VPN (test build v1.0.0).

Flutter (Dart) + official V2Ray core (`v2ray.exe` run as a subprocess).
The core, `wintun.dll` and `tun2socks.exe` are downloaded from their
official releases during the CI build — they are **not** committed to
this repo.

## Features (mirrors Android v1.5.0)

- Home: Connect / Disconnect, selected server, data used, session time
- Servers: All / Free / Premium tabs, per-server ping, favourites
- Redeem: redeem codes (one code = one device), Device ID shown
- Settings: Appearance (gold / red / blue / jade / thingyan, light / dark),
  Connection (Proxy / TUN Beta, custom DNS, Kill Switch),
  Split Tunnel (domain bypass list), About (since 2020), Contact
- System tray: right-click Connect / Disconnect / Quit, minimize to tray
- Proxy mode is the default (system proxy, no admin needed).
  TUN mode (wintun + tun2socks) is optional and needs admin once.
- Burmese + English UI.

## Honest limitations (test build)

- **Kill Switch** is a proxy-hold: on unexpected disconnect it leaves the
  system proxy pointing at the dead local port, so traffic is blocked
  (fail closed). No firewall rule is used — Windows cannot express
  "block everything except v2ray.exe" with netsh.
- **Split Tunnel** is a domain/IP bypass list via V2Ray routing rules.
  Per-app selection is **not** supported — the V2Ray core has no
  process-based routing matcher. The UI says this plainly.
- The test build uses default system TLS trust (no certificate pinning
  yet — Android pins the intermediate; the Windows pin is a known gap
  to close before a public release).
- TUN mode is Beta and untested on a real PC (CI runners cannot verify
  a live tunnel).

## Build

Push to `main` — GitHub Actions (`.github/workflows/build-windows.yml`)
builds the Flutter app on `windows-latest`, downloads the V2Ray core
(v5.53.0), wintun (0.14.1) and tun2socks (v2.7.0), stages them under
`v2ray/` next to the exe, compiles the Inno Setup installer, and uploads
three artifacts: the installer, the portable zip, and the unpacked
Release folder.

Local checks (Linux can run analyze + tests, not the Windows build):

```sh
flutter pub get
flutter analyze
flutter test
```
