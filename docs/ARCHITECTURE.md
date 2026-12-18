# Architecture

VSplit turns a single physical monitor into 2 or 3 independent macOS displays without hardware Picture-by-Picture (PBP) or a second cable.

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
    TC["CVMetalTextureCache<br/>Zero-copy MTLTexture"]
    RP["Single Render Pass<br/>1:1 pixel viewports"]
    CW["Borderless CanvasWindow<br/>Full-bleed on Physical Monitor"]
  end

  V0 --> S0 --> TC
  V1 --> S1 --> TC
  TC --> RP --> CW
```

### 1. Exact 1:1 Pane Planning (`SplitPlanner`)

Given a physical display with logical size `(pointWidth, pointHeight)`, pixel size `(canvasPixelWidth, canvasPixelHeight)`, backing scale (`1` or `2`), and refresh rate `Hz`:

- Interior pane point widths are rounded to even integers when possible, and the final pane receives the remainder so `sum(pane.pointWidth) == pointWidth` strictly.
- Pixel viewports on the physical `CAMetalLayer` tile `canvasPixelWidth` with zero gaps or scaling blur. For example, a 59" 7680×2160 @ 2x HiDPI monitor split 50/50 produces two exact 3840×2160 @ 2x (`1920×1080 pt`) virtual displays.
- Physical panel dimensions (`CGDisplayScreenSize`) are divided proportionally so macOS reports accurate DPI on every virtual display.

### 2. Virtual Displays (`VirtualDisplaySet`)

- Virtual displays are created with `CGVirtualDisplayDescriptor` using vendor ID `0x5653` (`"VS"`) so VSplit can always distinguish its own virtual displays from real monitors.
- Each display offers its target refresh rate (e.g. 120 Hz, 144 Hz, 240 Hz) plus a 60 Hz fallback, and explicitly selects the highest matching mode via `CGConfigureDisplayWithDisplayMode` (macOS otherwise tends to default new virtual displays to 60 Hz).
- When switching layouts (for example 50/50 to 60/40), new displays are created on free EDID slots before releasing old displays so the transition is smooth and never drops a clamshell Mac to zero displays.

### 3. Display Topology & Native Input (`DisplayTopology` + `CursorGuard`)

The hardest part of virtual-display splitting is making mouse and keyboard behavior feel completely native.

Instead of intercepting and re-injecting mouse/keyboard events:

1. VSplit places `V0, V1[, V2]` side by side at the physical monitor's **exact pre-split origin** `(P.minX, P.minY)`.
   - If the ultrawide sat above a MacBook built-in screen, the virtual monitors automatically sit above it in the exact same horizontal alignment.
   - If the ultrawide was the main display `(0, 0)` (clamshell mode), `V0` seamlessly becomes `(0, 0)`.
2. The physical display `P` is parked diagonally off-corner (such as `(V_last.maxX, V_last.maxY)`), choosing the first candidate corner that does not intersect any other active display.
3. Because the real macOS cursor lives directly on `V0, V1[, V2]`, all pointer movement, gestures, Mission Control, drag-and-drop, window snapping, and keyboard shortcuts are handled 100% natively by WindowServer with zero Accessibility event taps.
4. `CursorGuard` monitors pointer location and `CanvasWindow` tracking events (requiring no Accessibility permission). If the pointer ever lands on the parked physical display `P` (for instance right after activation or if macOS snaps an edge), `CGWarpMouseCursorPosition` immediately returns it to the corresponding position on `V0..Vn`. Holding `⌃⌥⇧` temporarily bypasses the guard.
5. On deactivation, `P` is restored to its exact pre-split origin before virtual displays are released.

### 4. Zero-Copy Capture & Metal Compositor (`PaneCapture` + `MetalCompositor`)

- One `SCStream` per virtual display captures `kCVPixelFormatType_32BGRA` (4:4:4 crisp text) or optional `kCVPixelFormatType_ARGB2101010LEPacked` (10-bit Display P3), with `showsCursor = true`, `scalesToFit = false`, and `queueDepth = 3`.
- Frames arrive as `IOSurface`-backed `CVPixelBuffer`s in Apple Silicon unified memory and are wrapped directly into `MTLTexture`s via `CVMetalTextureCacheCreateTextureFromImage` with zero copies.
- A coalescing `.userInteractive` render queue draws all panes side by side in a single Metal render pass into one `CAMetalLayer` matching the physical monitor's `CGColorSpace`.
- `displaySyncEnabled` defaults to `false` (triple-buffered, matching the lowest-latency path measured on Apple Silicon) and can be toggled to VSync in Settings.
- The optional stats HUD view is kept hidden (`isHidden = true`) when disabled so WindowServer can promote the full-bleed `CAMetalLayer` to Direct-to-Display scanout.
- When screen content is static, `ScreenCaptureKit` emits no `.complete` frames and the Metal compositor performs zero draws.

### 5. Hot-Plug, Unplug, and Sleep/Wake (`SplitManager`)

- **Physical monitor unplug:** `CGDisplayRegisterReconfigurationCallback` detects `.removeFlag` or `CGDisplayIsOnline(P) == 0` with zero debounce, immediately stopping capture, closing the canvas window, and destroying the virtual displays. macOS immediately evacuates all windows back to the MacBook's built-in display. VSplit enters `.standby` remembering the monitor's persistent UUID and layout.
- **Physical monitor plug-in:** After a 0.8 s link-negotiation settle window, VSplit matches the display's persistent UUID (`CGDisplayCreateUUIDFromDisplayID`) against saved profiles (or detects a newly connected ultrawide with aspect ratio >= 2.15:1) and automatically restores the split layout.
- **Sleep / wake:** Capture streams pause on `NSWorkspace.willSleepNotification` and `screensDidSleepNotification`. After wake (`didWakeNotification` / `screensDidWakeNotification`), VSplit gives Thunderbolt/DisplayPort links a two-stage settle window (1.2 s, retrying once at +2.0 s if not yet enumerated), re-asserts virtual display modes and canvas placement, and restarts capture cleanly (or transitions to `.standby` if unplugged during sleep).
- **Lock screen, Sign-In / Fast User Switching & Screen Saver:** VSplit observes `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`, `com.apple.screensaver.didstart` / `didstop`, and `NSWorkspace.sessionDidResignActiveNotification` / `sessionDidBecomeActiveNotification`. While locked, switching users, or running a screen saver, VSplit pauses `ScreenCaptureKit` capture, pauses `CursorGuard`, and hides `CanvasWindow` so the native macOS Lock Screen, password box, Touch ID prompt, and Screen Saver run directly on the physical monitor with 0% GPU overhead. If a virtual display was primary `(0, 0)` when the screen locks, VSplit temporarily promotes the physical monitor to `(0, 0)` (without destroying the virtual displays or their Spaces) so `loginwindow` always presents the password prompt on the physical screen, and restores the split arrangement on unlock.
- **Blackout watchdog & crash safety:** If `ScreenCaptureKit` fails to deliver any frame within 7 seconds of activation (or exceeds 3 recovery retries), VSplit automatically deactivates and restores the physical display so a clamshell user can never be stranded behind a blank window. Because `CGVirtualDisplay` objects belong to the VSplit process, quitting or crashing immediately causes WindowServer to remove the virtual displays and return the physical monitor to normal single-display operation.
