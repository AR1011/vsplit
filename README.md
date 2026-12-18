# VSplit

Turn a single ultrawide monitor over one Thunderbolt or HDMI cable into two, three, or four independent macOS displays.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" width="900" alt="VSplit menu bar panel splitting a 57-inch 7680x2160 ultrawide monitor into two independent 4K virtual displays with the live stats HUD">
  </picture>
</p>

VSplit creates native virtual displays via CoreGraphics (`CGVirtualDisplay`), captures each one in zero-copy unified GPU memory with `ScreenCaptureKit`, and composites them side by side onto your physical monitor in a single `Metal` render pass.

Each split region behaves like its own real macOS monitor:

- Independent menu bars and Dock placement
- Independent full-screen apps and macOS Spaces per half
- Native window dragging and snapping between monitors
- Screen share just one half in Zoom, Meet, Teams, or Slack
- Automatic activation when you plug in your ultrawide and instant teardown when you unplug your laptop

## Features

- **Single-cable multi-monitor (2, 3, or 4 displays):** Split a 57"/59" 7680×2160 ultrawide into two independent 4K (3840×2160 HiDPI) desktops, or split any ultrawide into 2, 3, or 4 monitors — including **Main + 2 Stacked**, **4 Columns**, and **2×2 Quad** 2D grids.
- **Direct `IOSurface → Metal` pipeline:** `ScreenCaptureKit` delivers `IOSurface`-backed `32BGRA` (or optional 10-bit `ARGB2101010` Display P3) frames wrapped once per `IOSurfaceID` directly into `MTLTexture`s with zero per-frame CoreVideo allocations, no encoding, no chroma subsampling, and no CPU copies.
- **Zero-latency Metal cursor overlay:** Composites the system cursor directly in Metal at live pointer coordinates instead of baking it into ScreenCaptureKit frames — cutting perceived pointer lag and avoiding unnecessary full-screen captures when moving the mouse on static desktops.
- **Native-panel pixel cap & Direct-to-Display scanout:** Automatically avoids oversampling scaled HiDPI modes beyond the physical panel's native pixels (~55% less GPU/capture bandwidth on scaled 49" monitors), with an optional Direct color scanout fast path and zero-wait minimum-interval pacing (~4 ms to glass, 0% GPU when idle).
- **Seamless laptop plug / unplug, Lock Screen & Screen Saver:** Unplugging immediately removes virtual displays so windows return to your MacBook screen; plugging back in restores your layout automatically. Pauses automatically on Lock Screen, Screen Saver, and Fast User Switching (promoting the physical monitor to primary while locked so `loginwindow` always shows the password prompt on screen).
- **Configurable layouts & Re-align:** One-click presets in the menu bar panel (`Single`, `50 / 50`, `60 / 40`, `40 / 60`, `25 / 50 / 25`, `33 / 33 / 33`, `Main + 2`, `4 Cols`, `2×2 Quad`) plus a custom 2/3/4-column ratio slider in Settings and a one-click **Re-align** button.
- **Global shortcuts:**
  - `⌃⌥⇧V` — Toggle split on / off
  - `⌃⌥⇧S` — Toggle the live FPS & latency stats overlay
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

To build, sign, notarize, and package a drag-to-Applications DMG release:

```sh
scripts/release.sh 0.1.0 --no-publish
```

### Permissions

1. **Screen Recording (required):** Needed by `ScreenCaptureKit` to capture the virtual displays and composite them onto your physical monitor. Grant permission in **System Settings › Privacy & Security › Screen & System Audio Recording** and restart VSplit if prompted.
2. **Accessibility (recommended):** Lets VSplit automatically pull existing and newly opened windows (such as Finder, Chrome, or Full-Screen apps) off the parked physical display onto your active split pane.

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/how-it-works-dark.png">
    <img src="docs/images/how-it-works-light.png" width="900" alt="VSplit pipeline: CGVirtualDisplay creates independent monitors, ScreenCaptureKit captures zero-copy IOSurfaces, and Metal composites them in one pass onto the physical ultrawide">
  </picture>
</p>

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for pipeline details, topology math, lock screen handling, and hot-plug recovery.

## Settings

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
    <img src="docs/images/settings-light.png" width="480" alt="VSplit Settings window with per-display auto-split rules, custom ratio slider, Metal performance toggles, and permissions">
  </picture>
</p>

## CLI & diagnostics

The binary inside `VSplit.app` also supports diagnostic flags:

```sh
# Inspect connected physical displays, refresh rates, and permissions
build/VSplit.app/Contents/MacOS/VSplit --list-displays

# Run unit self-tests (requires only Xcode Command Line Tools)
swift run vsplit-selftest

# Benchmark virtual display creation, topology, and Metal compositing on a simulated 7680x2160@120Hz ultrawide
build/VSplit.app/Contents/MacOS/VSplit --test-split 50/50 --simulate-ultrawide 7680x2160@120 --hidpi --synthetic-benchmark --duration 5
```

## Limitations

- **Private API:** `CGVirtualDisplay` is an undocumented CoreGraphics interface. It cannot be distributed on the Mac App Store and could change in future macOS updates.
- **Latency:** Although frames stay in unified GPU memory with no video encoding, compositing through `ScreenCaptureKit` + `Metal` adds roughly one display frame of latency compared to hardware Picture-by-Picture (PBP) over two cables.
- **DRM video:** Hardware-protected DRM streams (e.g. Safari Netflix/Apple TV+ HDCP playback) may render black in `ScreenCaptureKit` captures.
- **Custom cursors:** Zero-latency Metal cursor compositing is enabled by default (falling back cleanly to macOS's `ScreenCaptureKit` system cursor toggle in Settings if an app draws custom hardware cursor effects).

## License

MIT. See [LICENSE](LICENSE). Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).
