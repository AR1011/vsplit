# VSplit

Turn a single ultrawide monitor over one Thunderbolt or HDMI cable into two or three independent macOS displays.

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

- **Single-cable multi-monitor:** Split a 59" 7680×2160 ultrawide into two independent 4K (3840×2160 HiDPI) desktops, or split any 49"/57"/34" ultrawide into 2 or 3 displays.
- **Zero-copy Metal pipeline:** `ScreenCaptureKit` delivers `IOSurface`-backed `32BGRA` (or optional 10-bit `ARGB2101010` Display P3) frames straight to `CVMetalTextureCache` with no encoding, no chroma subsampling, and no CPU copies. Text stays 1:1 pixel-sharp.
- **Ultra-low latency present:** Presents directly to a full-bleed `CAMetalLayer` with `displaySyncEnabled = false` by default (configurable to VSync in Settings). Idle screens consume 0% GPU because ScreenCaptureKit only delivers changed frames.
- **Seamless laptop plug / unplug:** Unplugging your Thunderbolt or HDMI cable immediately tears down the virtual displays so macOS moves all windows straight back to your MacBook screen. Plugging back in restores your saved layout automatically.
- **Configurable layouts:** One-click presets in the menu bar panel (`Single`, `50 / 50`, `60 / 40`, `40 / 60`, `25 / 50 / 25`, `33 / 33 / 33`) plus a custom 2- or 3-pane ratio slider in Settings.
- **Native mouse & keyboard:** Because the virtual displays take the physical monitor's exact position in macOS's display arrangement, mouse movement, trackpad gestures, scrolling, drag-and-drop, and keyboard focus are 100% native WindowServer behavior — no input injection required. A built-in Cursor Guard prevents the pointer from wandering onto the parked physical display.
- **Optional window migration:** With Accessibility permission granted, activating a split automatically moves existing windows from the ultrawide onto their matching left/center/right virtual monitor.
- **Global shortcuts:**
  - `⌃⌥⇧V` — Toggle split on / off
  - `⌃⌥⇧S` — Toggle the live FPS & latency stats overlay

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
2. **Accessibility (optional):** Only needed if you want VSplit to automatically move existing windows from your ultrawide into the matching split panes on activation (or via **Gather Windows**).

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
- **Hardware cursor:** Cursor rendering uses `ScreenCaptureKit`'s `showsCursor = true`, so cursor latency matches frame compositing latency.

## License

MIT. See [LICENSE](LICENSE). Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).
