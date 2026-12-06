# Refreshed 2026-12-06 (1935-w558 batch, yoga): every ticked task cites the landing commit of its row; every open task names its row state. Not archived: six rows still build against these deltas.

## 1. Specs (this change)

- [x] 1.1 Distil the research into `plan/issues/research/open-it-browser-2026-10-12.md`
- [x] 1.2 ADDED `device-presets` and `browser-window-modes`
- [x] 1.3 MODIFIED `host-browser-mcp`, `local-web-preview`, `chromium-debug-variant`, `inference-engine-slots` (SLOT-6)
- [x] 1.4 File the implementation rows (fragment `20261012t230000z-1656-open-it-browser-macuahuitl.yaml`)

## 2. Already landed or in flight (other rows)

- [x] 2.1 Wayland-only display socket (1641-xbvq)
- [x] 2.2 Containerized `browser.open` admitting the preview port (1649-xqet)
- [x] 2.3 Per-window SNI-bound forwarder (1651-5t7n)
- [x] 2.4 Device catalogue and resolver, long tail, FE approximation (1643-q3at, 1644-u8b8, 1652-p8xv) — landed 5cef7962d, 9d9ee524d, 7c99cff4b
- [x] 2.5 `browser.open{device}` with CDP emulation and `browser.set_device` (1655-urz9) — landed b5566480a
- [ ] 2.6 macOS Metal confined helper (1654-6me6) — open: 1654-6me6 `ready`

## 3. Linux

- [x] 3.1 Development-mode CDP broker: typed tools plus raw `browser.cdp` on the per-lane socket (1656-iktu) — landed 60cf53163
- [x] 3.2 WebKit engine container for Apple presets (1656-tjv4) — landed e8077c4b5
- [ ] 3.3 Engine-neutral development-mode tools across CDP and the Playwright protocol (1656-twhk) — open: `ready`
- [x] 3.4 Framework image fonts and the `--no-sandbox` entrypoint fixture (1656-6c97) — landed b561786b6

## 4. macOS

- [ ] 4.1 virtio-gpu display on the tray's Linux VM and a `cage` kiosk window sized to the device (1656-cscv) — open: `blocked`
- [ ] 4.2 Opt-in Safari appliance in a separate macOS guest VM (1656-5rpe) — open: `ready`

## 5. Windows

- [ ] 5.1 WSLg browser window (Windows' own row)
- [ ] 5.2 AppContainer-confined NPU inference helper (1656-kbfh, child of 483) — open: `ready`
- [ ] 5.3 No host-browser launch anywhere: remove the launch sites, add the guard (1713-3v3f); the toast hand-off lands with 1702-bpnx — open: 1713-3v3f `implemented` (not landed), 1702-bpnx `ready`

## 6. Any host

- [ ] 6.1 Cheatsheet corrections: `--use-angle=d3d11` is Windows-only; virtio-gpu exists for Linux guests on macOS 13+ (1656-mqvk) — open: `ready`
- [ ] 6.2 Sync the deltas into `openspec/specs/` and stamp req-ids when the rows land
