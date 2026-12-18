# Contributing to VSplit

Thanks for your interest in contributing to VSplit.

## Building from source

VSplit builds with the Xcode Command Line Tools alone (Swift 6 toolchain, macOS 14 or later):

```sh
swift build
swift run vsplit-selftest
scripts/bundle.sh
```

`scripts/bundle.sh` compiles a release binary, draws `AppIcon.icns` via `scripts/app-icon.swift`, assembles `build/VSplit.app`, and ad-hoc signs it with a stable designated requirement (`dev.vsplit.app`) so macOS Screen Recording and Accessibility permissions survive rebuilds.

To sign with your own Developer ID certificate:

```sh
SIGN_ID="Developer ID Application: Your Name (TEAMID)" scripts/bundle.sh
```

## Project layout

- `Sources/CVirtualDisplay/` — Private `CGVirtualDisplay` Objective-C header and shim.
- `Sources/VSplitCore/` — Display enumeration, split layout math, virtual display lifecycle, topology planner, cursor guard, ScreenCaptureKit capture streams, zero-copy Metal compositor, and config persistence.
- `Sources/VSplitUI/` — Control Center-style menu bar panel, Settings window, mini layout previews, and stats HUD.
- `Sources/VSplit/` — App entry point, global hotkeys, and CLI diagnostic/benchmark commands (`--list-displays`, `--test-split`).
- `Tests/vsplit-selftest/` — Standalone self-test executable for layout geometry, topology, cursor mapping, and config serialization.
- `scripts/` — App icon generator, DMG background generator, bundling, and release/notarization scripts.

## Pull requests

- Keep changes focused and run `swift run vsplit-selftest` before opening a PR.
- Do not commit personal signing identities, Team IDs, IP addresses, or machine-specific paths.
