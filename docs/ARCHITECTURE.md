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

  subgraph Present["Metal Compositor (CAMetalLayer)"]
    TC["Direct IOSurface → MTLTexture<br/>Cached by IOSurfaceID"]
    CR["Zero-Latency Metal Cursor<br/>Live pointer overlay"]
    RP["Single Render Pass<br/>1:1 pixel viewports"]
    CW["Borderless CanvasWindow<br/>Full-bleed on Physical Monitor"]
  end

  V0 --> S0 --> TC
  V1 --> S1 --> TC
  TC --> RP
  CR --> RP
  RP --> CW
```

### 1. Exact 1:1 Pane Planning (`SplitPlanner`)

Given a physical display with logical size `(pointWidth, pointHeight)`, native-panel-capped canvas size `(canvasPixelWidth, canvasPixelHeight)`, backing scale (`1` or `2`), and refresh rate `Hz`:

- Interior pane point widths are snapped to 8-point multiples (while preserving exact even splits) so `CGVirtualDisplay` modes never fall back or misalign, and the final pane receives the remainder so `sum(pane.pointWidth) == pointWidth` strictly.
- Supports both 1D column layouts (`50/50`, `60/40`, `40/60`, `25/50/25`, `33/33/33`, `4 Cols`, custom 2/3/4-column ratios) and 2D grids (`Main + 2 Stacked`, `2×2 Quad`).
- **Native-panel pixel cap:** On scaled HiDPI modes where macOS renders a larger virtual backing buffer than the physical LCD panel (e.g. a 5120×1440 panel running "Looks like 3840×1080" at 7680×2160 virtual backing), `SplitPlanner` keeps virtual displays crisp at 2× Retina while capping `ScreenCaptureKit` capture and the `Metal` canvas to the monitor's native panel pixels (~55% less GPU/capture bandwidth).
- Physical panel dimensions (`CGDisplayScreenSize`) are divided proportionally so macOS reports accurate DPI on every virtual display.

### 2. Virtual Displays (`VirtualDisplaySet`)

- Virtual displays are created with `CGVirtualDisplayDescriptor` using vendor ID `0x5653` (`"VS"`) so VSplit can always distinguish its own virtual displays from real monitors.
- Each display offers its target refresh rate (e.g. 120 Hz, 144 Hz, 240 Hz), an intermediate 120 Hz fallback for > 120 Hz monitors, and a 60 Hz fallback, and explicitly selects the highest matching mode via `CGConfigureDisplayWithDisplayMode` (macOS otherwise tends to default new virtual displays to 60 Hz).
- When switching layouts (for example 50/50 to 60/40), new displays are created on free EDID slots before releasing old displays so the transition is smooth and never drops a clamshell Mac to zero displays.

### 3. Display Topology & Native Input (`DisplayTopology` + `CursorGuard`)

The hardest part of virtual-display splitting is making mouse and keyboard behavior feel completely native.

Instead of intercepting and re-injecting mouse/keyboard events:

1. VSplit places virtual displays at the physical monitor's **exact pre-split origin** `(P.minX, P.minY)` (or anchors `V0` at `(0, 0)` in clamshell mode when no other primary display exists, and avoids `(0, 0)` collisions if a built-in display re-appears after clamshell).
   - If the ultrawide sat above a MacBook built-in screen, the virtual monitors automatically sit above it in the exact same horizontal alignment.
   - If the ultrawide was the main display `(0, 0)` (clamshell mode), `V0` seamlessly becomes `(0, 0)`.
2. The physical display `P` is parked diagonally off-corner (such as `(V_union.maxX, V_union.maxY)`), choosing the first candidate corner that does not overlap or share an edge with any other active display.
3. Because the real macOS cursor lives directly on the virtual displays, all pointer movement, gestures, Mission Control, drag-and-drop, window snapping, and keyboard shortcuts are handled 100% natively by WindowServer with zero Accessibility event taps.
4. `CursorGuard` monitors pointer location and `CanvasWindow` tracking events (requiring no Accessibility permission). If the pointer ever lands on the parked physical display `P` (for instance right after activation or if macOS snaps an edge), `CGWarpMouseCursorPosition` immediately returns it to the corresponding position on the virtual displays (or clamps it back onto an adjacent MacBook screen). Holding `⌃⌥⇧` temporarily bypasses the guard.
5. On deactivation, virtual displays are destroyed **before** restoring `P`'s pre-split origin and saved full `CGDisplayMode` so WindowServer never collides `P` with `V0` at `(0, 0)` or leaves `P` stuck in a downgraded mode.

### 4. Zero-Copy Capture, Zero-Latency Cursor & Metal Compositor (`PaneCapture` + `CursorOverlayTracker` + `MetalCompositor`)

- One `SCStream` per virtual display captures `kCVPixelFormatType_32BGRA` (4:4:4 crisp text) or optional `kCVPixelFormatType_ARGB2101010LEPacked` (10-bit Display P3), with `queueDepth = 6` and `showsCursor = false` when Zero-Latency Metal Cursor is enabled.
- Frames arrive as `IOSurface`-backed `CVPixelBuffer`s in Apple Silicon unified memory and are wrapped directly into `MTLTexture`s via `MTLDevice.makeTexture(descriptor:iosurface:plane:)` cached by `IOSurfaceID` (validated against dimensions, pixel format, bytes-per-row, and underlying `IOSurfaceRef`) — zero per-frame CoreVideo wrapper allocations and zero CPU copies.
- `CursorOverlayTracker` monitors `NSEvent.mouseLocation` + `CGSCurrentCursorSeed()` + `CGCursorIsVisible()` and projects the pointer directly into the Metal render pass as an alpha-blended cursor quad, eliminating pointer capture lag and preventing full-frame captures when moving the mouse over static desktops.
- A coalescing `.userInteractive` render queue with a zero-wait minimum-interval pacer draws all panes in a single Metal render pass into one `CAMetalLayer` bound directly as `CanvasHostView.makeBackingLayer()`.
- `displaySyncEnabled` defaults to `false` (triple-buffered, lowest-latency path measured on Apple Silicon) and can be toggled to VSync in Settings. Direct color scanout tags the layer with the physical monitor's ICC profile so WindowServer skips full-screen color-matching shaders.
- The optional stats HUD view is completely detached from `CanvasWindow`'s view hierarchy when disabled so WindowServer can promote the full-bleed `CAMetalLayer` to Direct-to-Display scanout.
- When screen content is static and the pointer is stationary, `ScreenCaptureKit` emits no `.complete` frames and the Metal compositor performs zero draws.

### 5. Hot-Plug, Unplug, and Sleep/Wake (`SplitManager`)

- **Physical monitor unplug:** `CGDisplayRegisterReconfigurationCallback` detects `.removeFlag` or `CGDisplayIsOnline(P) == 0` with zero debounce, immediately stopping capture, closing the canvas window, and destroying the virtual displays. macOS immediately evacuates all windows back to the MacBook's built-in display. VSplit enters `.standby` remembering the monitor's persistent UUID and layout.
- **Physical monitor plug-in:** After a 0.8 s link-negotiation settle window, VSplit matches the display's persistent UUID (`CGDisplayCreateUUIDFromDisplayID`) against saved profiles (or detects a newly connected ultrawide with aspect ratio >= 2.15:1) and automatically restores the split layout.
- **Sleep / wake:** Capture streams pause on `NSWorkspace.willSleepNotification` and `screensDidSleepNotification`. After wake (`didWakeNotification` / `screensDidWakeNotification`), VSplit gives Thunderbolt/DisplayPort links a two-stage settle window (1.2 s, retrying once at +2.0 s if not yet enumerated), re-asserts virtual display modes and canvas placement, and restarts capture cleanly (or transitions to `.standby` if unplugged during sleep).
- **Lock screen, Sign-In / Fast User Switching & Screen Saver:** VSplit observes `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`, `com.apple.screensaver.didstart` / `didstop`, and `NSWorkspace.sessionDidResignActiveNotification` / `sessionDidBecomeActiveNotification`. While locked, switching users, or running a screen saver, VSplit pauses `ScreenCaptureKit` capture, pauses `CursorGuard`, and hides `CanvasWindow` so the native macOS Lock Screen, password box, Touch ID prompt, and Screen Saver run directly on the physical monitor with 0% GPU overhead. If a virtual display was primary `(0, 0)` when the screen locks, VSplit temporarily promotes the physical monitor to `(0, 0)` (without destroying the virtual displays or their Spaces) so `loginwindow` always presents the password prompt on the physical screen, and restores the split arrangement on unlock.
- **Blackout watchdog & crash safety:** If `ScreenCaptureKit` fails to deliver any frame within 7 seconds of activation (or exceeds 3 recovery retries), VSplit automatically deactivates and restores the physical display so a clamshell user can never be stranded behind a blank window. Because `CGVirtualDisplay` objects belong to the VSplit process, quitting or crashing immediately causes WindowServer to remove the virtual displays and return the physical monitor to normal single-display operation.
