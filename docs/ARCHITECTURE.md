# Architecture

VSplit turns a single physical monitor into 2, 3, or 4 independent macOS displays (side-by-side columns or 2D grids) without hardware Picture-by-Picture (PBP) or a second cable.

## Pipeline

```mermaid
flowchart LR
  subgraph Virtual["Virtual Displays (CGVirtualDisplay SPI)"]
    V0["VSplit Left<br/>Native Spaces / Apps"]
    V1["VSplit Right<br/>Native Spaces / Apps"]
  end

  subgraph Capture["Zero-Copy Capture (ScreenCaptureKit)"]
    S0["SCStream 0<br/>32BGRA / 10-bit IOSurface"]
    S1["SCStream 1<br/>32BGRA / 10-bit IOSurface"]
  end

  subgraph Present["DisplayCompositor (Direct default / Metal optional)"]
    DS["DirectSurfaceCompositor<br/>Zero-Metal IOSurface CALayers<br/>Coalesced CATransaction / CADisplayLink"]
    MC["MetalCompositor (Optional)<br/>IOSurface → MTLTexture<br/>10-bit Display P3 / CAMetalDisplayLink"]
    CR["Hardware Cursor Layer<br/>Live pointer overlay"]
    CW["Borderless CanvasWindow<br/>Full-bleed on Physical Monitor"]
  end

  V0 --> S0
  V1 --> S1
  S0 --> DS
  S1 --> DS
  S0 -. optional .-> MC
  S1 -. optional .-> MC
  DS --> CW
  MC --> CW
  CR --> CW
```

### 1. Exact 1:1 Pane Planning (`SplitPlanner`)

Given a physical display with logical size `(pointWidth, pointHeight)`, native-panel-capped canvas size `(canvasPixelWidth, canvasPixelHeight)`, backing scale (`1` or `2`), and effective refresh rate `Hz` (optionally capped via `VirtualRefreshCap`: Match Physical, Max 120 Hz, or Max 60 Hz):

- Interior pane point widths are snapped to 8-point multiples (while preserving exact even splits) so `CGVirtualDisplay` modes never fall back or misalign, and the final pane receives the remainder so `sum(pane.pointWidth) == pointWidth` strictly.
- Supports both 1D column layouts (`50/50`, `60/40`, `40/60`, `25/50/25`, `33/33/33`, `4 Cols`, custom 2/3/4-column ratios) and 2D grids (`Main + 2 Stacked`, `2×2 Quad`).
- **Native-panel pixel cap:** On scaled HiDPI modes where macOS renders a larger virtual backing buffer than the physical LCD panel (e.g. a 5120×1440 panel running "Looks like 3840×1080" at 7680×2160 virtual backing), `SplitPlanner` keeps virtual displays crisp at 2× Retina while capping `ScreenCaptureKit` capture and the presentation canvas to the monitor's native panel pixels (~55% less bandwidth).
- Physical panel dimensions (`CGDisplayScreenSize`) are divided proportionally so macOS reports accurate DPI on every virtual display.

### 2. Virtual Displays (`VirtualDisplaySet`)

- Virtual displays are created with `CGVirtualDisplayDescriptor` using vendor ID `0x5653` (`"VS"`) so VSplit can always distinguish its own virtual displays from real monitors.
- Each display offers its target refresh rate (e.g. 120 Hz, 144 Hz, 240 Hz), an intermediate 120 Hz fallback for > 120 Hz monitors, and a 60 Hz fallback, and explicitly selects the highest matching mode via `CGConfigureDisplayWithDisplayMode` (macOS otherwise tends to default new virtual displays to 60 Hz).
- When switching layouts (for example 50/50 to 60/40), new displays are created on free EDID slots before releasing old displays so transitions never drop a clamshell Mac to zero displays. `VirtualDisplaySet` tracks both active and retiring virtual display references weakly so rapid switches never reuse a still-live EDID serial, and `waitUntilReady` accepts either logical point or initial 1× pixel HiDPI dimensions for fast startup (~0.26 s).

### 3. Display Topology & Native Input (`DisplayTopology` + `CursorGuard`)

Instead of intercepting and re-injecting mouse/keyboard events:

1. VSplit places virtual displays at the physical monitor's **exact pre-split origin** `(P.minX, P.minY)` (anchoring `V0` at `(0, 0)` when no other primary display exists, and running a pairwise non-overlapping placement solver `TopologyPlanner.resolveNonOverlappingOrigins` whenever a built-in or third monitor overlaps after lid-open/clamshell transitions).
   - If the ultrawide sat above a MacBook built-in screen, the virtual monitors automatically sit above it in the exact same horizontal alignment.
   - If the ultrawide was the main display `(0, 0)` (clamshell mode), `V0` seamlessly becomes `(0, 0)`.
2. The physical display `P` is parked diagonally off-corner (such as `(V_union.maxX, V_union.maxY)`), choosing the first candidate corner that does not overlap or share an edge with any other active display.
3. Because the real macOS cursor lives directly on the virtual displays, all pointer movement, gestures, Mission Control, drag-and-drop, window snapping, and keyboard shortcuts are handled 100% natively by WindowServer with zero Accessibility event taps.
4. `CursorGuard` shares live pointer samples with `CursorOverlayTracker` (no duplicate polling timer and no Accessibility permission required). If the pointer ever lands on the parked physical display `P`, `CGWarpMouseCursorPosition` immediately returns it to the corresponding virtual display (or clamps it back onto an adjacent MacBook screen). Holding `⌃⌥⇧` temporarily bypasses the guard.
5. On initial activation, VSplit briefly mirrors `P` onto `V0` so WindowServer natively evacuates pre-existing Spaces and Full-Screen apps off `P`, then atomically applies the split arrangement and restores `P`'s saved `CGDisplayMode`. On deactivation, virtual displays are destroyed **before** restoring `P`'s pre-split origin and full display mode.

### 4. Zero-Copy Capture, Direct `IOSurface` Scanout & Optional `Metal` (`PaneCapture` + `DirectSurfaceCompositor` + `MetalCompositor`)

- **ScreenCaptureKit capture (`PaneCapture`):** One `SCStream` per virtual display captures `kCVPixelFormatType_32BGRA` (4:4:4 crisp text) or optional `kCVPixelFormatType_ARGB2101010LEPacked` (10-bit Display P3), with `queueDepth = 4`, `shouldBeOpaque = true`, conditional `scalesToFit` (enabled only when capture size differs from virtual backing size), and zero-allocation CoreFoundation frame attachment lookup. `SCStream.updateConfiguration` calls for dynamic throttling (Mission Control 60 fps pacing or opt-in Adaptive unfocused-pane pacing) are strictly serialized with retry backoff.
- **Zero-Metal Direct `IOSurface` Scanout (`DirectSurfaceCompositor`, default):** Conforms to `DisplayCompositor` and binds each pane's `IOSurface` directly to its own opaque `CALayer` (`paneLayers[i].contents = surfRef`) with `IOSurfaceID` deduplication inside a single coalesced `CATransaction`. VSplit executes **0 Metal shaders, 0 command buffers, 0 swapchain allocations (~14–19 MB total RAM), and 0 `nextDrawable()` waits**, and updating one active pane never touches static panes. When `displaySyncEnabled` is on, an auto-pausing macOS 14+ `CADisplayLink` aligns dirty commits to the physical vblank.
- **Optional Single-Pass Metal Compositor (`MetalCompositor`):** Available in Settings when 10-bit Display P3 or custom shader color-matching is preferred. Wraps `IOSurface`s directly into `MTLTexture`s cached by `IOSurfaceID` and supports immediate triple-buffered present or a dedicated-RunLoop `CAMetalDisplayLink` when VSync is enabled.
- **Hardware-composited cursor (`CursorOverlayTracker`):** Monitors `NSEvent.mouseLocation` + `CGSCurrentCursorSeed()` + `CGCursorIsVisible()`, suspending its polling timer to 0 Hz when idle and updating an independent `CALayer` so moving the pointer over a static desktop triggers zero GPU redraws or full-frame captures.
- **App Nap prevention & 0 Hz idle:** While a split is active, `SplitManager` holds a `.userInitiatedAllowingIdleSystemSleep` + `.latencyCritical` `ProcessInfo` activity token so macOS never throttles unfocused `LSUIElement` timers. The stranded-window / Mission Control audit timer (`WindowGather.auditPhysicalDisplay` running off-main on a utility queue) suspends completely to **0 Hz** while idle, waking on Space switches, trackpad gestures, Mission Control shortcuts, or app activations.
- **Stats HUD (`StatsOverlayView`):** Displays the active scanout backend (`Direct` vs `Metal`), composite FPS, capture-to-glass latency (`SCStreamFrameInfo.displayTime`), per-pane measured FPS and target Hz (`D1 120/120Hz · D2 60/60Hz`), and canvas resolution. Completely detached from `CanvasWindow` when disabled so WindowServer keeps Direct-to-Display scanout optimal.

### 5. Hot-Plug, Sleep/Wake, Lock Screen & Self-Healing (`SplitManager`)

- **Physical monitor unplug & plug-in:** `CGDisplayRegisterReconfigurationCallback` detects `.removeFlag` or `CGDisplayIsOnline(P) == 0` immediately, tearing down capture, canvas, and virtual displays so macOS returns all windows to the built-in display, and entering `.standby`. Plugging back in matches the monitor's persistent UUID (`CGDisplayCreateUUIDFromDisplayID`) after a 0.8 s settle window and restores the layout automatically.
- **Sleep / wake:** Capture streams, compositor, and canvas pause on `willSleepNotification` / `screensDidSleepNotification` (releasing retained `IOSurface`s). On wake, a two-stage settle window (1.2 s, retrying once at +2.0 s for slow Thunderbolt/DP link training) re-asserts virtual modes and restarts the pipeline cleanly.
- **Lock screen, Sign-In / Fast User Switching & Screen Saver:** Observers for `com.apple.screenIsLocked` / `screenIsUnlocked`, `screensaver.didstart` / `didstop`, and `sessionDidResignActive` / `sessionDidBecomeActive` pause capture and hide `CanvasWindow` while preserving virtual displays and Spaces. If a virtual display was primary `(0, 0)` on lock, VSplit temporarily promotes the physical monitor to `(0, 0)` so `loginwindow` renders the unlock prompt on screen; if the screen locks while asleep, `pendingLockPromotion` defers promotion until display wake and retries cleanly.
- **Presentation-aware blackout watchdog & escalating stall recovery:** The 7-second startup watchdog only cancels after `onPanesPresented` confirms every pane has actually presented (`(presentedMask & expectedPaneMask) == expectedPaneMask`). Stopped capture streams undergo coalesced, surgical per-pane recovery with per-pane failure counters; persistent compositor stalls escalate cleanly across Stage 1 (capture refresh), Stage 2 (compositor & canvas rebuild), and Stage 3 (safe deactivation and physical display restoration).
- **Deterministic lifecycle testing (`SplitBackend` + `vsplit-selftest`):** Core subsystems (`VirtualDisplayManaging`, `DisplayTopologyManaging`, `PaneCaptureControlling`, `CanvasWindowControlling`, `DisplayCompositor`) sit behind lightweight protocols injected via `SplitRuntimeEnvironment`, letting `swift run vsplit-selftest` deterministically verify rapid layout switches, sleep→lock→wake deferred promotion, stall escalation/reset, creation/pipeline rollback, and blackout watchdog recovery without touching physical monitors.

### 6. Verified Self-Updater & Redacted Diagnostics (`UpdateChecker` + `DiagnosticsExporter`)

- **Cryptographically verified 1-click self-update (`UpdateChecker`):** Strictly offline unless the user clicks **Check for Updates…** or opts into launch checks. Validates canonical GitHub Releases HTTPS URLs, downloads `VSplit-X.Y.Z.zip` and `SHA256SUMS` over an ephemeral session, verifies exact `CryptoKit` SHA-256, checks anti-downgrade SemVer, enforces pinned Apple Developer ID Team ID via `SecStaticCodeCheckValidityWithErrors` plus Gatekeeper `spctl --assess`, shuts down any active split cleanly, atomically swaps the `.app` bundle with automatic rollback on error, and relaunches preserving macOS TCC permissions.
- **Redacted diagnostics export (`DiagnosticsExporter`):** One-click **Copy Diagnostics** in Settings captures version, hardware summary, permissions, configuration, physical/virtual display topology and live modes, compositor stats, and recent log lines (`~/Library/Logs/VSplit.log`, `0600`, symlink-refusing) while scrubbing usernames, home paths, local hostnames, IPv4 addresses, Team IDs, open app names in window-gather logs, and consistently pseudonymizing display UUIDs (`<uuid-1>`, `<uuid-2>`, …).
