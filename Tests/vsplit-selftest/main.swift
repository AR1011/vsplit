import CoreGraphics
import Foundation
import VSplitCore

private var failures = 0
private var passed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passed += 1
    } else {
        failures += 1
        fputs("FAIL \(file):\(line): \(message)\n", stderr)
    }
}

private func runTest(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        print("  ok  \(name)")
    } catch {
        failures += 1
        fputs("FAIL \(name): threw \(error)\n", stderr)
    }
}

print("Running vsplit-selftest...")

runTest("50/50 split on 59-inch 7680x2160 @2x HiDPI 120Hz") {
    let panes = SplitPlanner.plan(
        pointWidth: 3840,
        pointHeight: 1080,
        canvasPixelWidth: 7680,
        canvasPixelHeight: 2160,
        scale: 2,
        refreshRate: 120,
        physicalSizeMM: CGSize(width: 1396, height: 393),
        layout: .even2
    )
    check(panes.count == 2, "expected 2 panes")
    check(panes[0].pointWidth == 1920 && panes[1].pointWidth == 1920, "expected 1920pt each")
    check(panes[0].pixelWidth == 3840 && panes[0].pixelHeight == 2160, "expected 4K pane 0")
    check(panes[1].pixelWidth == 3840 && panes[1].pixelHeight == 2160, "expected 4K pane 1")
    check(panes[0].canvasRectPx == CGRect(x: 0, y: 0, width: 3840, height: 2160), "pane 0 canvas rect")
    check(panes[1].canvasRectPx == CGRect(x: 3840, y: 0, width: 3840, height: 2160), "pane 1 canvas rect")
    check(panes[0].refreshRate == 120, "refresh rate preserved")
}

runTest("60/40 split has exact pixel tiling without gaps") {
    let panes = SplitPlanner.plan(
        pointWidth: 3840,
        pointHeight: 1080,
        canvasPixelWidth: 7680,
        canvasPixelHeight: 2160,
        scale: 2,
        refreshRate: 120,
        physicalSizeMM: CGSize(width: 1396, height: 393),
        layout: .wideLeft
    )
    check(panes.count == 2, "expected 2 panes")
    check(panes.map(\.pointWidth).reduce(0, +) == 3840, "point sum exact")
    check(panes.map { Int($0.canvasRectPx.width) }.reduce(0, +) == 7680, "pixel sum exact")
    check(panes[0].canvasRectPx.maxX == panes[1].canvasRectPx.minX, "panes contiguous")
    check(panes[0].pointWidth == 2304 && panes[1].pointWidth == 1536, "exact 60/40 widths")
}

runTest("3-way splits (25/50/25 and 33/33/33) on 5120x1440 @240Hz") {
    for layout in [SplitLayout.centerFocus, SplitLayout.even3] {
        let panes = SplitPlanner.plan(
            pointWidth: 5120,
            pointHeight: 1440,
            canvasPixelWidth: 5120,
            canvasPixelHeight: 1440,
            scale: 1,
            refreshRate: 240,
            physicalSizeMM: CGSize(width: 1190, height: 335),
            layout: layout
        )
        check(panes.count == 3, "expected 3 panes for \(layout.shortTitle)")
        check(panes.map(\.pointWidth).reduce(0, +) == 5120, "point sum exact")
        check(panes.map { Int($0.canvasRectPx.width) }.reduce(0, +) == 5120, "pixel sum exact")
        check(panes[0].canvasRectPx.maxX == panes[1].canvasRectPx.minX, "pane 0-1 contiguous")
        check(panes[1].canvasRectPx.maxX == panes[2].canvasRectPx.minX, "pane 1-2 contiguous")
        check(panes[2].canvasRectPx.maxX == 5120, "pane 2 reaches right edge")
    }
}

runTest("Topology places virtuals at physical origin and parks physical without overlap") {
    let physical = CGRect(x: 0, y: 0, width: 3840, height: 1080)
    let macbookBelow = CGRect(x: 1164, y: 1080, width: 1512, height: 982)
    let arrangement = TopologyPlanner.planArrangement(
        physicalFrame: physical,
        virtualSizes: [CGSize(width: 1920, height: 1080), CGSize(width: 1920, height: 1080)],
        otherDisplayFrames: [macbookBelow]
    )
    check(arrangement.virtualOrigins == [CGPoint(x: 0, y: 0), CGPoint(x: 1920, y: 0)], "virtuals replace physical")
    let parked = CGRect(origin: arrangement.parkedPhysicalOrigin, size: physical.size)
    check(!parked.intersects(CGRect(x: 0, y: 0, width: 1920, height: 1080)), "no overlap with V0")
    check(!parked.intersects(CGRect(x: 1920, y: 0, width: 1920, height: 1080)), "no overlap with V1")
    check(!parked.intersects(macbookBelow), "no overlap with MacBook screen")
}

runTest("CursorMapper redirects parked-display coordinates cleanly") {
    let phys = CGRect(x: 3840, y: 1080, width: 3840, height: 1080)
    let vLeft = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let vRight = CGRect(x: 1920, y: 0, width: 1920, height: 1080)

    let initial = CursorMapper.redirectPoint(
        cursorInPhysical: CGPoint(x: 3840 + 2880, y: 1080 + 540),
        physicalBounds: phys,
        virtualBounds: [vLeft, vRight],
        lastValidPoint: nil
    )
    check(initial != nil, "initial redirect non-nil")
    if let initial {
        check(abs(initial.x - 2880) < 1.0 && abs(initial.y - 540) < 1.0, "proportional mapping accurate")
    }

    let edgeBounce = CursorMapper.redirectPoint(
        cursorInPhysical: CGPoint(x: 3841, y: 1081),
        physicalBounds: phys,
        virtualBounds: [vLeft, vRight],
        lastValidPoint: CGPoint(x: 3839, y: 1079)
    )
    check(edgeBounce != nil && vRight.contains(edgeBounce!), "edge bounce stays inside right virtual display")
    if let edgeBounce {
        check(abs(edgeBounce.x - 3838) < 1.0, "edge bounce hugs right bezel")
    }
}

runTest("Layout CLI parser and config JSON round-trip") {
    check(SplitLayout.parse("50/50") == .even2, "parse 50/50")
    check(SplitLayout.parse("60/40") == .wideLeft, "parse 60/40")
    check(SplitLayout.parse("25/50/25") == .centerFocus, "parse 25/50/25")
    check(SplitLayout.parse("single") == .single, "parse single")
    if case .custom(let ratios)? = SplitLayout.parse("70/30") {
        check(ratios.count == 2 && abs(ratios[0] - 0.7) < 0.001 && abs(ratios[1] - 0.3) < 0.001, "parse custom 70/30")
    } else {
        check(false, "expected custom layout for 70/30")
    }

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vsplit-test-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    var cfg = VSplitConfig()
    cfg.tenBitColor = true
    cfg.profiles["test-uuid"] = DisplayProfile(displayName: "Ultrawide 59", autoSplit: true, layout: .centerFocus)
    cfg.save(to: tmp)
    let loaded = VSplitConfig.load(from: tmp)
    check(loaded == cfg, "config round-trip equal")
}

runTest("Narrow displays safely refuse invalid splits") {
    let tooNarrow = SplitPlanner.plan(
        pointWidth: 500,
        pointHeight: 800,
        canvasPixelWidth: 1000,
        canvasPixelHeight: 1600,
        scale: 2,
        refreshRate: 60,
        physicalSizeMM: CGSize(width: 200, height: 320),
        layout: .even2
    )
    check(tooNarrow.isEmpty, "narrow display returns empty pane plan")
}

runTest("Topology parks physical with zero shared edges against MacBook below/right") {
    let physical = CGRect(x: 0, y: 0, width: 3840, height: 1080)
    let macbookBelowRight = CGRect(x: 2328, y: 1080, width: 1512, height: 982)
    let arrangement = TopologyPlanner.planArrangement(
        physicalFrame: physical,
        virtualSizes: [CGSize(width: 1920, height: 1080), CGSize(width: 1920, height: 1080)],
        otherDisplayFrames: [macbookBelowRight]
    )
    let parked = CGRect(origin: arrangement.parkedPhysicalOrigin, size: physical.size)
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, CGRect(x: 0, y: 0, width: 1920, height: 1080)), "no shared edge with V0")
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, CGRect(x: 1920, y: 0, width: 1920, height: 1080)), "no shared edge with V1")
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, macbookBelowRight), "no shared edge with MacBook below-right")
}

runTest("CursorMapper keeps cursor on MacBook screen when bouncing off parked edge") {
    let phys = CGRect(x: 3840, y: 1080, width: 3840, height: 1080)
    let vLeft = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let vRight = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
    let macbook = CGRect(x: 2328, y: 1080, width: 1512, height: 982)

    let bounce = CursorMapper.redirectPoint(
        cursorInPhysical: CGPoint(x: 3841, y: 1400),
        physicalBounds: phys,
        virtualBounds: [vLeft, vRight],
        otherValidBounds: [macbook],
        lastValidPoint: CGPoint(x: 3839, y: 1400)
    )
    check(bounce != nil && macbook.contains(bounce!), "cursor stays on MacBook screen instead of teleporting to V0")
}

runTest("Forward-compatible partial JSON config decoding preserves saved profiles") {
    let partialJSON = """
    {
      "profiles": {
        "u1": { "displayName": "Ultrawide", "autoSplit": true, "layout": { "even2": {} } }
      },
      "tenBitColor": true
    }
    """.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(VSplitConfig.self, from: partialJSON)
    check(decoded.tenBitColor == true, "preserves explicit field")
    check(decoded.profiles["u1"]?.displayName == "Ultrawide", "preserves saved profile")
    check(decoded.cursorGuardEnabled == true, "fills missing fields with defaults")
}

runTest("Clamshell mode always anchors V0 (Left) at (0,0) and V1 (Right) strictly to its right") {
    let stalePhysical = CGRect(x: -1000, y: -1440, width: 5120, height: 1440)
    let arrangement = TopologyPlanner.planArrangement(
        physicalFrame: stalePhysical,
        virtualSizes: [CGSize(width: 2560, height: 1440), CGSize(width: 2560, height: 1440)],
        otherDisplayFrames: []
    )
    check(arrangement.virtualOrigins == [CGPoint(x: 0, y: 0), CGPoint(x: 2560, y: 0)], "V0=(0,0) and V1=(2560,0) in clamshell")
    let parked = CGRect(origin: arrangement.parkedPhysicalOrigin, size: stalePhysical.size)
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, CGRect(x: 0, y: 0, width: 2560, height: 1440)), "no shared edge with V0")
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, CGRect(x: 2560, y: 0, width: 2560, height: 1440)), "no shared edge with V1")
}

runTest("4-display 2x2 Quad, Main+2 Stacked, and 4 Columns 2D layouts") {
    // 2x2 Quad on 57" 7680x2160 @2x (3840x1080 pt)
    let quad = SplitPlanner.plan(
        pointWidth: 3840,
        pointHeight: 1080,
        canvasPixelWidth: 7680,
        canvasPixelHeight: 2160,
        scale: 2,
        refreshRate: 120,
        physicalSizeMM: CGSize(width: 1396, height: 393),
        layout: .quad2x2
    )
    check(quad.count == 4, "quad2x2 has 4 panes")
    check(quad[0].canvasRectPt == CGRect(x: 0, y: 0, width: 1920, height: 540), "quad top-left")
    check(quad[1].canvasRectPt == CGRect(x: 1920, y: 0, width: 1920, height: 540), "quad top-right")
    check(quad[2].canvasRectPt == CGRect(x: 0, y: 540, width: 1920, height: 540), "quad bottom-left")
    check(quad[3].canvasRectPt == CGRect(x: 1920, y: 540, width: 1920, height: 540), "quad bottom-right")

    let quadArr = TopologyPlanner.planArrangement(
        physicalFrame: CGRect(x: 0, y: 0, width: 3840, height: 1080),
        virtualLocalFrames: quad.map(\.canvasRectPt),
        otherDisplayFrames: []
    )
    check(quadArr.virtualOrigins == [
        CGPoint(x: 0, y: 0), CGPoint(x: 1920, y: 0),
        CGPoint(x: 0, y: 540), CGPoint(x: 1920, y: 540),
    ], "quad 2D topology origins exact")

    // Main + 2 Stacked on 5120x1440
    let stack = SplitPlanner.plan(
        pointWidth: 5120,
        pointHeight: 1440,
        canvasPixelWidth: 5120,
        canvasPixelHeight: 1440,
        scale: 1,
        refreshRate: 144,
        physicalSizeMM: CGSize(width: 1190, height: 335),
        layout: .mainAndStack
    )
    check(stack.count == 3, "mainAndStack has 3 panes")
    check(stack[0].canvasRectPt.height == 1440 && stack[1].canvasRectPt.height == 720 && stack[2].canvasRectPt.height == 720, "main full height, right stacked")
    check(stack[0].canvasRectPt.maxX == stack[1].canvasRectPt.minX && stack[1].canvasRectPt.maxY == stack[2].canvasRectPt.minY, "mainAndStack seams exact")

    // 4 Columns on 5120x1440
    let cols4 = SplitPlanner.plan(
        pointWidth: 5120,
        pointHeight: 1440,
        canvasPixelWidth: 5120,
        canvasPixelHeight: 1440,
        scale: 1,
        refreshRate: 144,
        physicalSizeMM: CGSize(width: 1190, height: 335),
        layout: .even4
    )
    check(cols4.count == 4 && cols4.allSatisfy { $0.pointWidth == 1280 }, "4 columns exact 1280pt each")
}

runTest("Native-panel pixel cap caps captureWidth/Height on scaled HiDPI") {
    // 5120x1440 physical panel running scaled HiDPI "Looks like 3840x1080" (7680x2160 virtual backing)
    let panes = SplitPlanner.plan(
        pointWidth: 3840,
        pointHeight: 1080,
        canvasPixelWidth: 5120,
        canvasPixelHeight: 1440,
        scale: 2,
        refreshRate: 144,
        physicalSizeMM: CGSize(width: 1190, height: 335),
        layout: .even2
    )
    check(panes.count == 2, "2 panes")
    check(panes[0].pixelWidth == 3840 && panes[0].pixelHeight == 2160, "virtual display keeps 2x Retina backing")
    check(panes[0].captureWidth == 2560 && panes[0].captureHeight == 1440, "capture capped to native panel pixels")
    check(panes[0].canvasRectPx.width == 2560 && panes[1].canvasRectPx.maxX == 5120, "canvas tiles 5120px exactly")
}

runTest("CursorCanvasProjector projects 2x2 Quad coordinates accurately") {
    let vBounds = [
        CGRect(x: 0, y: 0, width: 1920, height: 540),
        CGRect(x: 1920, y: 0, width: 1920, height: 540),
        CGRect(x: 0, y: 540, width: 1920, height: 540),
        CGRect(x: 1920, y: 540, width: 1920, height: 540),
    ]
    let pxRects = [
        CGRect(x: 0, y: 0, width: 3840, height: 1080),
        CGRect(x: 3840, y: 0, width: 3840, height: 1080),
        CGRect(x: 0, y: 1080, width: 3840, height: 1080),
        CGRect(x: 3840, y: 1080, width: 3840, height: 1080),
    ]
    // Center of bottom-right virtual display -> (5760, 1620) in 7680x2160 canvas pixels
    let proj = CursorCanvasProjector.project(
        cgPoint: CGPoint(x: 2880, y: 810),
        virtualBounds: vBounds,
        paneRectsPx: pxRects,
        cursorSizePt: CGSize(width: 20, height: 20),
        hotSpotPt: CGPoint(x: 4, y: 4)
    )
    check(proj.visible, "cursor visible inside bottom-right pane")
    check(abs(proj.canvasRectPx.minX - (5760 - 8)) < 1.0 && abs(proj.canvasRectPx.minY - (1620 - 8)) < 1.0, "hotspot-adjusted pixel coords exact")

    // Cursor at exact bottom pixel row (auto-hide Dock, y == maxY) and right bezel (x == maxX) stays visible.
    let bottomEdge = CursorCanvasProjector.project(
        cgPoint: CGPoint(x: 960, y: 1080),
        virtualBounds: vBounds,
        paneRectsPx: pxRects,
        cursorSizePt: CGSize(width: 20, height: 20),
        hotSpotPt: CGPoint(x: 4, y: 4)
    )
    check(bottomEdge.visible, "cursor stays visible at inclusive bottom edge y == maxY")

    let rightEdge = CursorCanvasProjector.project(
        cgPoint: CGPoint(x: 3840, y: 540),
        virtualBounds: vBounds,
        paneRectsPx: pxRects,
        cursorSizePt: CGSize(width: 20, height: 20),
        hotSpotPt: CGPoint(x: 4, y: 4)
    )
    check(rightEdge.visible, "cursor stays visible at inclusive right edge x == maxX")

    // Cursor outside virtual displays (e.g. on MacBook below) -> hidden
    let offscreen = CursorCanvasProjector.project(
        cgPoint: CGPoint(x: 1500, y: 1500),
        virtualBounds: vBounds,
        paneRectsPx: pxRects,
        cursorSizePt: CGSize(width: 20, height: 20),
        hotSpotPt: .zero
    )
    check(!offscreen.visible, "cursor hidden when on built-in MacBook display")
}

runTest("Clamshell-to-lid-open avoids overlapping built-in display at (0,0)") {
    let savedClamshellPhysical = CGRect(x: 0, y: 0, width: 3840, height: 1080)
    let macbookPrimary = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let arr = TopologyPlanner.planArrangement(
        physicalFrame: savedClamshellPhysical,
        virtualSizes: [CGSize(width: 1920, height: 1080), CGSize(width: 1920, height: 1080)],
        otherDisplayFrames: [macbookPrimary]
    )
    let v0 = CGRect(origin: arr.virtualOrigins[0], size: CGSize(width: 1920, height: 1080))
    let v1 = CGRect(origin: arr.virtualOrigins[1], size: CGSize(width: 1920, height: 1080))
    let parked = CGRect(origin: arr.parkedPhysicalOrigin, size: savedClamshellPhysical.size)
    check(!v0.intersects(macbookPrimary) && !v1.intersects(macbookPrimary), "virtual displays do not overlap built-in primary at (0,0)")
    check(v0.maxY == macbookPrimary.minY && v1.maxY == macbookPrimary.minY, "virtual displays sit flush above built-in display")
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, macbookPrimary), "parked physical does not touch built-in display")
    check(!TopologyPlanner.overlapsOrSharesEdge(parked, v0) && !TopologyPlanner.overlapsOrSharesEdge(parked, v1), "parked physical does not touch virtuals")
}

runTest("UpdateChecker semver comparison and strict release URL validation") {
    check(UpdateChecker.isNewer("0.2.0", than: "0.1.2"), "0.2.0 > 0.1.2")
    check(UpdateChecker.isNewer("1.0.0", than: "0.9.9"), "1.0.0 > 0.9.9")
    check(UpdateChecker.isNewer("v0.2.1+build.4", than: "0.2.0"), "strips v prefix and +build metadata")
    check(UpdateChecker.isNewer("0.2.0", than: "0.2.0-beta.1"), "stable > prerelease")
    check(!UpdateChecker.isNewer("0.2.0-rc.1", than: "0.2.0"), "prerelease is not newer than stable")
    check(UpdateChecker.isNewer("0.2.0-rc.2", than: "0.2.0-rc.1"), "prerelease numeric ordering")
    check(!UpdateChecker.isNewer("0.2.0", than: "0.2.0"), "equal is not newer")
    check(!UpdateChecker.isNewer("0.1.9", than: "0.2.0"), "older is not newer")

    check(UpdateChecker.validatedReleaseURL("https://github.com/AR1011/vsplit/releases/tag/v0.2.1") != nil, "accepts official GitHub release URL")
    check(UpdateChecker.validatedReleaseURL("http://github.com/AR1011/vsplit/releases/tag/v0.2.1") == nil, "rejects http scheme")
    check(UpdateChecker.validatedReleaseURL("file:///Applications/Calculator.app") == nil, "rejects file scheme")
    check(UpdateChecker.validatedReleaseURL("https://evil.example.com/AR1011/vsplit/releases") == nil, "rejects untrusted host")
    check(UpdateChecker.validatedReleaseURL("https://github.com/other/repo/releases") == nil, "rejects other repo")
}

runTest("WindowGather detects stranded windows on parked physical display accurately") {
    let phys = CGRect(x: 5120, y: 1440, width: 5120, height: 1440)
    check(WindowGather.isWindowOnPhysical(CGRect(x: 5300, y: 1600, width: 1200, height: 800), physicalBounds: phys), "window inside physical detected")
    check(!WindowGather.isWindowOnPhysical(CGRect(x: 100, y: 100, width: 1200, height: 800), physicalBounds: phys), "window on V0 ignored")
    check(!WindowGather.isWindowOnPhysical(CGRect(x: 5200, y: 1500, width: 32, height: 32), physicalBounds: phys), "tiny tooltip/status window ignored")
    check(WindowGather.isWindowOnPhysical(CGRect(x: 4900, y: 1500, width: 1000, height: 700), physicalBounds: phys), "mostly-overlapping window detected")
    check(WindowGather.isDesktopBackdrop(appName: "Finder", role: "AXWindow", subrole: "", title: "", frame: phys, physicalBounds: phys), "Finder full-display backdrop skipped")
    check(!WindowGather.isDesktopBackdrop(appName: "Finder", role: "AXWindow", subrole: "AXStandardWindow", title: "Documents", frame: CGRect(x: 5300, y: 1600, width: 900, height: 600), physicalBounds: phys), "real Finder window rescued")
}

print("Result: \(passed) assertions passed, \(failures) failed.")
exit(failures == 0 ? 0 : 1)
