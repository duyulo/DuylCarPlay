# Benelli 552X contribution

This patch adds four independently persisted presets under Benelli: 2024, 2024 Test 2,
2025 and 2026. Existing output IDs 0–53 are unchanged; the new IDs are 54–57.

- The generic 2024 preset uses the existing native TRK PXC settings (initial 1280×720).
- 2024 Test 2 / 2025 / 2026 use the contributor's EasyConn legacy transport: initial
  800×480, negotiated dashboard canvas, 30 FPS, 6 Mbps, H.264 Baseline 3.1.
- These three presets negotiate CarPlay audio capabilities even when phone audio is
  selected, then wait up to 45 seconds for decoded video before opening the dashboard
  connection. This avoids an idle dashboard pull queue while iPhone video is absent.
- The dashboard destination defaults to 192.168.0.1 and remains user-editable. After
  a disconnect, stale sockets are closed and a new handshake is attempted only after
  the original local Wi-Fi address returns, bounded by the existing three-minute limit.

The contributor reported successful 24/25/26 model-year connections with the earlier
custom build using this engine. This rebased upstream integration has NOT been compiled
or tested on a vehicle; presets remain experimental. This is not a claim that all first-frame,
long-session reconnect or navigation-latency reports are resolved.

The vendored OpenCfMotoCore package is the transport dependency used by the working
legacy implementation, not just a rename of the native PXC preset. Original supporting
sources, fixtures, AGPL license and attribution are retained. Only the explicitly selected
552X legacy presets use it. Other models, audio routing choices, author support links,
update channel and deployment targets are unchanged.

## Validation on macOS

```sh
bash Tools/test_motorcycle.sh
swift test --package-path Vendor/OpenCfMotoKit
bash Tools/test_easyconn_bridge.sh
python3 Tools/generate_project.py
```

The bridge smoke test uses two temporary loopback aliases (198.18.0.1/2) and requires
sudo for ifconfig; its trap removes both aliases. It exercises a local fake dashboard,
not a motorcycle. An Xcode app build and real-vehicle retest are still required.
