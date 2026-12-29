# VSplit

Turn a single ultrawide monitor over one Thunderbolt or HDMI cable into two, three, or four independent macOS displays.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" width="900" alt="VSplit menu bar panel splitting a 57-inch 7680x2160 ultrawide monitor into two independent 4K virtual displays with the live stats HUD">
  </picture>
</p>

VSplit creates native virtual displays via CoreGraphics (`CGVirtualDisplay`), captures each one in zero-copy unified GPU memory with `ScreenCaptureKit`, and presents them side by side onto your physical monitor via **Zero-Metal direct `IOSurface` `CALayer` scanout** (with an optional single-pass `Metal` compositor for 10-bit Display P3 workflows).

Each split region behaves like its own real macOS monitor:

- Independent menu bars and Dock placement
- Independent full-screen apps and macOS Spaces per pane
- Native window dragging and snapping between monitors
- Screen share just one pane in Zoom, Meet, Teams, or Slack
- Automatic activation when you plug in your ultrawide and instant teardown when you unplug your laptop

## Features

- **Single-cable multi-monitor (2, 3, or 4 displays):** Split a 57"/59" 7680×2160 ultrawide into two independent 4K (3840×2160 HiDPI) desktops, or split any ultrawide into 2, 3, or 4 monitors — including **Main + 2 Stacked**, **4 Columns**, and **2×2 Quad** 2D grids.
- **Zero-Metal direct `IOSurface` scanout (default):** `ScreenCaptureKit` delivers zero-copy `IOSurface` frames directly into opaque `CALayer` panes in a single coalesced `CATransaction` — **0% VSplit GPU usage**, **~14–19 MB** memory footprint, locked 120 Hz throughput (~6.6 ms latency), and zero Metal swapchain drawable stalls. Switch to the single-pass `Metal` compositor anytime in Settings for 10-bit `ARGB2101010` Display P3 rendering.
- **0 Hz event-driven idle & Adaptive pane pacing:** Suspends background audit timers completely when idle (within ~1–2% GPU of a bare desktop), disables macOS App Nap while split so high-refresh displays never randomly throttle, and includes opt-in **Adaptive unfocused-pane pacing** (native refresh rate under your cursor, soft 60 Hz cap on background panes) plus a **Virtual display refresh rate cap** (`Match Physical / Max 120 Hz / Max 60 Hz`).
- **Zero-latency hardware cursor:** Composites the system pointer in a dedicated hardware `CALayer` at live pointer coordinates instead of baking it into `ScreenCaptureKit` frames — eliminating pointer capture lag and avoiding full-frame captures when moving the mouse over static desktops.
- **Native-panel pixel cap & optional `CADisplayLink` VSync:** Avoids oversampling scaled HiDPI modes beyond the physical panel's native pixels (~55% less capture bandwidth on scaled 49" monitors), with immediate ultra-low-latency present or auto-pausing `CADisplayLink` vblank-synced commits.
- **Seamless laptop plug / unplug, Lock Screen & Screen Saver:** Unplugging immediately removes virtual displays so windows return to your MacBook screen; plugging back in restores your layout automatically. Pauses automatically on Sleep, Lock Screen, Screen Saver, and Fast User Switching (promoting the physical monitor to primary while locked — including deferred promotion when waking straight into a locked screen — so `loginwindow` always shows the password prompt on screen).
- **Configurable layouts & Re-align:** One-click presets in the menu bar panel (`Single`, `50 / 50`, `60 / 40`, `40 / 60`, `25 / 50 / 25`, `33 / 33 / 33`, `Main + 2`, `4 Cols`, `2×2 Quad`) plus a custom 2/3/4-column ratio slider in Settings and a one-click **Re-align** button.
- **Verified 1-click self-updater & redacted diagnostics:** Offline by default with an optional launch check and Menu Bar update badge. Signed releases verify SHA-256 checksums, pinned Apple Developer ID Team ID, and Gatekeeper notarization (`spctl`) before cleanly tearing down any active split, atomically swapping `VSplit.app`, and relaunching. Settings also includes **Copy Diagnostics**, which copies display topology, active modes, and recent logs with usernames, paths, UUIDs, hostnames, IPs, and app names redacted.
- **Global shortcuts:**
  - `⌃⌥⇧V` — Toggle split on / off
  - `⌃⌥⇧S` — Toggle the live scanout, FPS, per-pane Hz, and latency stats HUD
  - `⌃⌥⇧R` — Re-align displays, refresh capture streams, and rescue stranded windows
  - `⌃⌥⇧1` / `⌃⌥⇧2` / `⌃⌥⇧3` / `⌃⌥⇧4` — Switch directly to Single, 50/50, 33/33/33, or 2×2 Quad

## Requirements

- Apple Silicon Mac (Intel Macs are untested).
- macOS 14 (Sonoma) or later.
- Swift 6 toolchain (Xcode Command Line Tools are enough to build from source).

## Quick start

### Build from source

```sh
scripts/bundle.sh        # -> build/VSplit.app (ad-hoc signed with stable bundle requirement)
```

Copy `build/VSplit.app` to `/Applications` and launch it.

To sign with your own Developer ID certificate:

```sh
SIGN_ID="Developer ID Application: Your Name (TEAMID)" scripts/bundle.sh
```

To build, sign, notarize, and package a drag-to-Applications DMG + `.zip` + `SHA256SUMS` release:

```sh
scripts/release.sh 0.2.7 --no-publish
```

### Permissions

1. **Screen Recording (required):** Needed by `ScreenCaptureKit` to capture the virtual displays and present them onto your physical monitor. Grant permission in **System Settings › Privacy & Security › Screen & System Audio Recording** and restart VSplit if prompted.
2. **Accessibility (recommended):** Lets VSplit automatically pull existing and newly opened windows (such as Finder, Chrome, or Full-Screen apps) off the parked physical display onto your active split pane.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/how-it-works-dark.png">
    <img src="docs/images/how-it-works-light.png" width="900" alt="VSplit pipeline: CGVirtualDisplay creates independent monitors, ScreenCaptureKit captures zero-copy IOSurfaces, and VSplit presents them onto the physical ultrawide">
  </picture>
</p>

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for pipeline details, Zero-Metal direct `IOSurface` vs `Metal` scanout, topology math, lock screen handling, self-updater verification, and hot-plug recovery.

## Settings

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
    <img src="docs/images/settings-light.png" width="480" alt="VSplit Settings window with per-display auto-split rules, custom ratio slider, scanout performance toggles, updates, diagnostics, and permissions">
  </picture>
</p>

## CLI & diagnostics

The binary inside `VSplit.app` also supports diagnostic and benchmark flags:

```sh
# Inspect connected physical displays, refresh rates, and permissions
build/VSplit.app/Contents/MacOS/VSplit --list-displays

# Run unit & deterministic SplitManager lifecycle self-tests (requires only Xcode Command Line Tools)
swift run vsplit-selftest

# Benchmark virtual display creation, topology, and compositing on a simulated 7680x2160@120Hz ultrawide
build/VSplit.app/Contents/MacOS/VSplit --test-split 50/50 --simulate-ultrawide 7680x2160@120 --hidpi --synthetic-benchmark --duration 5
```

## Limitations

- **Private API:** `CGVirtualDisplay` is an undocumented CoreGraphics interface. It cannot be distributed on the Mac App Store and could change in future macOS updates.
- **Latency:** Although frames stay in unified GPU memory with no video encoding, capturing through `ScreenCaptureKit` adds roughly half to one display frame (~6.6 ms at 120 Hz) compared to hardware Picture-by-Picture (PBP) over two cables.
- **DRM video:** Hardware-protected DRM streams (e.g. Safari Netflix/Apple TV+ HDCP playback) may render black in `ScreenCaptureKit` captures.
- **Custom cursors:** Zero-latency hardware cursor compositing is enabled by default (falling back cleanly to macOS's `ScreenCaptureKit` system cursor toggle in Settings if an app draws custom hardware cursor effects).

## License

MIT. See [LICENSE](LICENSE). Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).
