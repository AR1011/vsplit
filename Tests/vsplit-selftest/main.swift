import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore
import VSplitCore

@MainActor
private var failures = 0
@MainActor
private var passed = 0

@MainActor
private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passed += 1
    } else {
        failures += 1
        fputs("FAIL \(file):\(line): \(message)\n", stderr)
    }
}

private func runTest(_ name: String, _ body: @MainActor () throws -> Void) {
    MainActor.assumeIsolated {
        do {
            try body()
            print("  ok  \(name)")
        } catch {
            failures += 1
            fputs("FAIL \(name): threw \(error)\n", stderr)
        }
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

    // Lid-open when macOS places MacBook built-in display at (3416, 0) overlapping a 3-way split's right pane:
    // V0 must stay anchored at (0, 0), virtuals stay strictly contiguous, and MacBook moves cleanly below with zero overlap.
    let split3 = CGRect(x: 0, y: 0, width: 5120, height: 1440)
    let macbookSide = CGRect(x: 3416, y: 0, width: 1512, height: 982)
    let arr3 = TopologyPlanner.planArrangement(
        physicalFrame: split3,
        virtualSizes: [CGSize(width: 1704, height: 1440), CGSize(width: 1712, height: 1440), CGSize(width: 1704, height: 1440)],
        otherDisplayFrames: [macbookSide]
    )
    let allOrigins3 = arr3.virtualOrigins + arr3.adjustedOtherOrigins
    check(allOrigins3.contains(where: { abs($0.x) < 1 && abs($0.y) < 1 }), "at least one display occupies primary origin (0,0)")
    check(arr3.virtualOrigins == [CGPoint(x: 0, y: 0), CGPoint(x: 1704, y: 0), CGPoint(x: 3416, y: 0)], "3-way virtuals contiguous from (0,0)")
    check(arr3.adjustedOtherOrigins.count == 1, "adjusted MacBook origin returned")
    let adjustedMacBook = CGRect(origin: arr3.adjustedOtherOrigins[0], size: macbookSide.size)
    check(adjustedMacBook.minY == 1440, "MacBook placed cleanly below virtual row")
    let parked3 = CGRect(origin: arr3.parkedPhysicalOrigin, size: split3.size)
    check(!TopologyPlanner.overlapsOrSharesEdge(parked3, adjustedMacBook), "parked physical does not touch adjusted MacBook")
    for (o, w) in zip(arr3.virtualOrigins, [1704.0, 1712.0, 1704.0]) {
        let vf = CGRect(origin: o, size: CGSize(width: w, height: 1440))
        check(!vf.intersects(adjustedMacBook), "no virtual overlaps adjusted MacBook")
        check(!TopologyPlanner.overlapsOrSharesEdge(parked3, vf), "parked physical does not touch virtual")
    }

    // Multi-monitor collision counterexample: MacBook overlaps virtual union at (3416, 0) while a second
    // stationary monitor ALREADY occupies (1804, 1440) directly below the center of the virtual union.
    let existingBelow = CGRect(x: 1804, y: 1440, width: 1512, height: 982)
    let arrMulti = TopologyPlanner.planArrangement(
        physicalFrame: split3,
        virtualSizes: [CGSize(width: 1704, height: 1440), CGSize(width: 1712, height: 1440), CGSize(width: 1704, height: 1440)],
        otherDisplayFrames: [macbookSide, existingBelow]
    )
    check(arrMulti.adjustedOtherOrigins.count == 2, "two adjusted other origins returned")
    let rVirtuals = zip(arrMulti.virtualOrigins, [1704.0, 1712.0, 1704.0]).map { CGRect(origin: $0, size: CGSize(width: $1, height: 1440)) }
    let rMacBook = CGRect(origin: arrMulti.adjustedOtherOrigins[0], size: macbookSide.size)
    let rExisting = CGRect(origin: arrMulti.adjustedOtherOrigins[1], size: existingBelow.size)
    let rParked = CGRect(origin: arrMulti.parkedPhysicalOrigin, size: split3.size)
    let allRects = rVirtuals + [rMacBook, rExisting, rParked]
    check(allRects.contains(where: { abs($0.minX) < 1 && abs($0.minY) < 1 }), "multi-monitor arrangement anchors (0,0)")
    check(rExisting.origin == existingBelow.origin, "stationary monitor stays put")
    for i in 0..<allRects.count {
        for j in (i + 1)..<allRects.count {
            check(!allRects[i].intersects(allRects[j]), "multi-monitor displays \(i) and \(j) are pairwise disjoint")
        }
    }
}

runTest("Mission Control Dock window classifier rejects transparent, tiny, and normal full-screen Dock windows") {
    check(!WindowGather.isMissionControlDockWindow(owner: "Dock", name: "", layer: 20, alpha: 0.0, bounds: CGRect(x: 0, y: -1, width: 1, height: 1)), "rejects transparent 1x1 Dock window at y=-1")
    check(!WindowGather.isMissionControlDockWindow(owner: "Dock", name: "", layer: 20, alpha: 0.0, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)), "rejects transparent full-screen Dock window")
    check(!WindowGather.isMissionControlDockWindow(owner: "Dock", name: "", layer: 20, alpha: 1.0, bounds: CGRect(x: 0, y: 1360, width: 1400, height: 80)), "rejects normal bottom Dock bar")
    check(!WindowGather.isMissionControlDockWindow(owner: "Dock", name: "Dock", layer: 20, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1704, height: 1440)), "rejects normal full-display Dock host window named 'Dock'")
    check(!WindowGather.isMissionControlDockWindow(owner: "Dock", name: "", layer: 20, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1704, height: 1440)), "rejects unnamed layer-20 window at y=0")
    check(WindowGather.isMissionControlDockWindow(owner: "Dock", name: "", layer: 18, alpha: 1.0, bounds: CGRect(x: 0, y: -1, width: 2560, height: 1440)), "accepts visible Mission Control backdrop at y=-1")
    check(WindowGather.isMissionControlDockWindow(owner: "Dock", name: "Mission Control", layer: 20, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)), "accepts named Mission Control window")
    check(!WindowGather.isMissionControlDockWindow(owner: "Finder", name: "Mission Control", layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)), "rejects non-Dock window")
}

runTest("Strict SplitLayout parsing rejects malformed or tiny ratios") {
    check(SplitLayout.parse("50/bad/50") == nil, "rejects malformed middle component")
    check(SplitLayout.parse("95/5") == nil, "rejects <=5% ratio instead of collapsing to single")
    check(SplitLayout.parse("5/45/50") == nil, "rejects 3-way with <=5% ratio instead of altering pane count")
    check(SplitLayout.parse("50//50") == nil, "rejects empty component")
    check(SplitLayout.parse("nan/50") == nil, "rejects non-finite NaN component")
    check(SplitLayout.parse("30/40/30")?.paneCount == 3, "accepts valid 3-way custom layout")
}

runTest("VSplitConfig lossy profile decoding and virtualRefreshCap round-trip") {
    let rawJSON = """
    {
      "profiles": {
        "GOOD-UUID": { "displayName": "Ultrawide", "autoSplit": true, "layout": { "even3": {} } },
        "BAD-UUID": { "displayName": 12345, "layout": "corrupted" }
      },
      "virtualRefreshCap": "hz60"
    }
    """.data(using: .utf8)!
    let decoded = try! JSONDecoder().decode(VSplitConfig.self, from: rawJSON)
    check(decoded.profiles.count == 1, "preserves valid profile when another profile is corrupted")
    check(decoded.profiles["GOOD-UUID"]?.layout == .even3, "valid profile decoded intact")
    check(decoded.virtualRefreshCap == .hz60, "virtualRefreshCap decodes hz60")
    check(decoded.decoupledCursorLayer == true, "decoupledCursorLayer defaults to true for backward compatibility")
    check(decoded.useDirectSurfaceCompositor == true, "useDirectSurfaceCompositor defaults to true for backward compatibility")
    check(decoded.adaptivePanePacing == false, "adaptivePanePacing defaults to false")
    check(decoded.checkUpdatesOnLaunch == false, "checkUpdatesOnLaunch defaults to false (offline by default)")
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

    check(UpdateChecker.validatedReleaseURL("https://github.com/AR1011/vsplit/releases/tag/v0.2.4") != nil, "accepts official GitHub release tag URL")
    check(UpdateChecker.validatedReleaseURL("https://github.com/AR1011/vsplit/releases/latest") != nil, "accepts official releases/latest URL")
    check(UpdateChecker.validatedReleaseURL("http://github.com/AR1011/vsplit/releases/tag/v0.2.4") == nil, "rejects http scheme")
    check(UpdateChecker.validatedReleaseURL("file:///Applications/Calculator.app") == nil, "rejects file scheme")
    check(UpdateChecker.validatedReleaseURL("https://evil.example.com/AR1011/vsplit/releases/tag/v0.2.4") == nil, "rejects untrusted host")
    check(UpdateChecker.validatedReleaseURL("https://github.com/other/repo/releases/tag/v0.2.4") == nil, "rejects other repo")
    check(UpdateChecker.validatedReleaseURL("https://github.com/AR1011/vsplit/../../other/repo") == nil, "rejects path traversal")
    check(UpdateChecker.validatedReleaseURL("https://github.com:8443/AR1011/vsplit/releases/tag/v0.2.4") == nil, "rejects nonstandard port")
    check(UpdateChecker.validatedReleaseURL("https://user@github.com/AR1011/vsplit/releases/tag/v0.2.4") == nil, "rejects embedded credentials")
    check(UpdateChecker.validatedReleaseURL("https://github.com/AR1011/vsplit/issues/1") == nil, "rejects non-release path")
    check(UpdateChecker.validatedDownloadURL("https://github.com/AR1011/vsplit/releases/download/v0.2.5/VSplit-0.2.5.zip") != nil, "accepts canonical release asset download URL")
    check(UpdateChecker.validatedDownloadURL("https://github.com/AR1011/vsplit/releases/download/../tag/v0.2.5") == nil, "rejects download path traversal")
    let sampleSums = "0a55acf451fc2880acfabaeb2dba4df408764edcf7a7a739b973efabc5c732c4  VSplit-0.2.5.zip\n"
    check(UpdateChecker.parseSHA256(forFilename: "VSplit-0.2.5.zip", in: sampleSums) == "0a55acf451fc2880acfabaeb2dba4df408764edcf7a7a739b973efabc5c732c4", "parses SHA256SUMS accurately")
    check(UpdateChecker.parseSHA256(forFilename: "Other.zip", in: sampleSums) == nil, "returns nil for missing SHA256SUMS filename")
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

// MARK: - Diagnostics Redaction & Report Tests

runTest("DiagnosticsExporter redacts user paths, IPs, hostnames, Team IDs, app names, and pseudonymizes UUIDs") {
    let sample = """
    2026-12-29 12:00:00.000 [INFO] config: failed to decode /Users/alice/Library/Application Support/VSplit/config.json
    2026-12-29 12:00:01.000 [INFO] window gather: moved 'Private Banking App' -> VSplit Left
    2026-12-29 12:00:02.000 [INFO] window gather: exiting full-screen for 'SecretVideoPlayer' trapped on parked physical display
    2026-12-29 12:00:03.000 [INFO] updater: verified VSplit 0.2.7 (Team AB12CD34EF, SHA-256 ok, Gatekeeper ok)
    2026-12-29 12:00:04.000 [INFO] host=Alices-MacBook-Pro.local ip=192.168.1.42 user=alice full=Alice Smith
    2026-12-29 12:00:05.000 [INFO] displayA=11111111-2222-3333-4444-555555555555 displayB=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE repeatA=11111111-2222-3333-4444-555555555555
    """
    let redacted = DiagnosticsExporter.redact(
        sample,
        username: "alice",
        fullName: "Alice Smith",
        homeDirectory: "/Users/alice",
        hostNames: ["Alices-MacBook-Pro.local"]
    )
    check(!redacted.contains("/Users/alice"), "home path redacted")
    check(redacted.contains("/Users/<redacted>/Library/Application Support/VSplit/config.json"), "preserves relative config path")
    check(!redacted.contains("Private Banking App"), "window gather moved app name redacted")
    check(!redacted.contains("SecretVideoPlayer"), "window gather fullscreen app name redacted")
    check(redacted.contains("window gather: moved '<app>' -> VSplit Left"), "preserves pane destination")
    check(!redacted.contains("AB12CD34EF"), "Team ID redacted")
    check(redacted.contains("Team <redacted>"), "Team ID placeholder present")
    check(!redacted.contains("Alices-MacBook-Pro.local"), "hostname redacted")
    check(!redacted.contains("192.168.1.42"), "IPv4 redacted")
    check(!redacted.contains("Alice Smith"), "full name redacted")
    check(!redacted.contains("11111111-2222-3333-4444-555555555555"), "raw UUID A redacted")
    check(!redacted.contains("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"), "raw UUID B redacted")
    check(redacted.contains("displayA=<uuid-1> displayB=<uuid-2> repeatA=<uuid-1>"), "UUIDs pseudonymized consistently")
}

runTest("SystemMetricsSampler collects hardware summary and live telemetry cleanly") {
    let hw = SystemMetricsSampler.hardwareSummary()
    check(!hw.isEmpty && hw.contains("cores") && hw.contains("GB RAM"), "hardware summary formatted cleanly")
    let sampler = SystemMetricsSampler()
    let s1 = sampler.sample()
    let s2 = sampler.sample()
    check(s1.vsplitFootprintMB > 0, "reports positive memory footprint MB")
    check(!s1.thermalState.isEmpty, "reports thermal state")
    check(s2.vsplitCPUPct >= 0 && s2.vsplitCPUPct <= 1000, "CPU percentage bounded")
    check(s2.compactLogSummary.contains("vsCPU=") && s2.compactLogSummary.contains("ram=") && s2.compactLogSummary.contains("thermal="), "compact summary includes key fields")
}

// MARK: - SplitManager Async Lifecycle Tests (Lightweight Mocks)

private final class MockVirtualDisplay: VirtualDisplayHandle {
    let spec: SplitPaneSpec
    let slot: Int
    let displayID: CGDirectDisplayID
    var selectBestModeCalls = 0

    init(spec: SplitPaneSpec, slot: Int, displayID: CGDirectDisplayID) {
        self.spec = spec
        self.slot = slot
        self.displayID = displayID
    }

    func selectBestMode() {
        selectBestModeCalls += 1
    }
}

private final class MockVirtualDisplaySet: VirtualDisplayManaging {
    var handles: [any VirtualDisplayHandle] = []
    var shouldFailNextCreate = false
    var readyDelay: Double = 0.01
    var nextDisplayID: CGDirectDisplayID = 5000
    var createCalls = 0
    var destroyCalls = 0
    var lastTerminatedCallback: ((CGDirectDisplayID) -> Void)?
    private var nextSlot = 0

    @discardableResult
    func createHandles(
        specs: [SplitPaneSpec],
        wideGamut: Bool,
        onTerminated: ((CGDirectDisplayID) -> Void)?
    ) -> [any VirtualDisplayHandle]? {
        createCalls += 1
        if shouldFailNextCreate {
            shouldFailNextCreate = false
            return nil
        }
        let oldSlots = Set(handles.map(\.slot))
        var occupied = oldSlots
        var created: [MockVirtualDisplay] = []
        for spec in specs {
            let slot = (0..<32).first(where: { !occupied.contains($0) }) ?? nextSlot
            occupied.insert(slot)
            nextSlot = max(nextSlot, slot + 1)
            let id = nextDisplayID
            nextDisplayID += 1
            created.append(MockVirtualDisplay(spec: spec, slot: slot, displayID: id))
        }
        handles = created
        lastTerminatedCallback = onTerminated
        return created
    }

    func destroyAll() {
        if !handles.isEmpty {
            destroyCalls += 1
            handles.removeAll()
        }
    }

    func waitUntilReady(minDelay: Double, timeout: Double, completion: @escaping () -> Void) {
        let snapshotIDs = handles.map(\.displayID)
        let delay = max(readyDelay, minDelay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.handles.map(\.displayID) == snapshotIDs else { return }
            completion()
        }
    }
}

private final class MockTopology: DisplayTopologyManaging {
    var wasPromotedForLock = false
    var shouldFailArrangement = false
    var shouldFailEvacuation = false
    var shouldFailLockPromotion = false
    var evacuationCalls = 0
    var applyCalls = 0
    var promoteCalls = 0
    var restoreCalls = 0
    var lastRestoredDisplayID: CGDirectDisplayID?

    func capturePhysicalModeIfNeeded(for physical: PhysicalDisplay, updateExisting: Bool) {}

    @discardableResult
    func beginSpaceEvacuation(physical: PhysicalDisplay, onto primaryVirtual: any VirtualDisplayHandle) -> Bool {
        evacuationCalls += 1
        return !shouldFailEvacuation
    }

    @discardableResult
    func applySplitArrangement(physical: PhysicalDisplay, virtuals: [any VirtualDisplayHandle]) -> Bool {
        applyCalls += 1
        if shouldFailArrangement { return false }
        wasPromotedForLock = false
        return true
    }

    func areVirtualsOrderedCorrectly(
        virtuals: [any VirtualDisplayHandle],
        physicalID: CGDirectDisplayID,
        expectedPhysicalSize: CGSize?
    ) -> Bool {
        true
    }

    @discardableResult
    func promotePhysicalForLockIfNeeded(physicalID: CGDirectDisplayID, virtuals: [any VirtualDisplayHandle]) -> Bool {
        promoteCalls += 1
        if shouldFailLockPromotion { return false }
        wasPromotedForLock = true
        return true
    }

    @discardableResult
    func restorePhysicalOrigin(displayID: CGDirectDisplayID, forceClear: Bool) -> Bool {
        restoreCalls += 1
        lastRestoredDisplayID = displayID
        wasPromotedForLock = false
        return true
    }
}

private final class MockCompositor: DisplayCompositor {
    let rootLayer = CALayer()
    var onStats: ((CompositorStats) -> Void)?
    var onPanesPresented: ((UInt64) -> Void)?
    var onPipelineStall: (() -> Void)?

    var invalidateCacheCalls = 0
    var forceRedrawCalls = 0
    var clearToBlackCalls = 0
    var stopCalls = 0
    var seamFlashCalls = 0

    func submitFrame(paneIndex: Int, pixelBuffer: CVPixelBuffer, capturedSec: Double) {}
    func invalidateSurfaceCache() { invalidateCacheCalls += 1 }
    func setDisplaySyncEnabled(_ enabled: Bool) {}
    func setTransientVSync(_ active: Bool) {}
    func setShowSeamDivider(_ show: Bool) {}
    func triggerSeamFlash() { seamFlashCalls += 1 }
    func forceRedraw() { forceRedrawCalls += 1 }
    func clearToBlack() { clearToBlackCalls += 1 }
    func updateCursorShape(_ snapshot: CursorShapeSnapshot) {}
    func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor) {}
    func clearMetalCursor() {}
    func updateRootLayout(bounds: CGRect, scale: CGFloat) {}
    func stop() {
        stopCalls += 1
        onStats = nil
        onPanesPresented = nil
        onPipelineStall = nil
    }
}

@MainActor
private final class MockCanvasWindow: CanvasWindowControlling {
    var syncCalls = 0
    var hideAndCloseCalls = 0
    var displayLinkAttachCalls = 0
    func syncToPhysicalScreen() { syncCalls += 1 }
    func setOverlayView(_ view: NSView?) {}
    func updateCursorShape(_ snapshot: CursorShapeSnapshot) {}
    func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor, canvasSizePx: CGSize) {}
    func clearCursorLayer() {}
    func attachDisplayLinkIfSupported(to compositor: any DisplayCompositor) { displayLinkAttachCalls += 1 }
    func hideAndClose() { hideAndCloseCalls += 1 }
}

private final class MockPaneCapture: PaneCaptureControlling {
    let paneIndex: Int
    let refreshRate: Double
    var onFrame: ((Int, CVPixelBuffer, Double) -> Void)?
    var onFirstCompleteFrame: ((Int) -> Void)?
    var onPermissionDenied: (() -> Void)?
    var onStopped: ((Int, Error?) -> Void)?
    var onConfigRestoreFailed: ((Int) -> Void)?

    var startCalls = 0
    var stopCalls = 0
    var throttledFPSHistory: [Double?] = []
    var currentThrottledFPS: Double?

    init(paneIndex: Int, refreshRate: Double, initialThrottledFPS: Double?) {
        self.paneIndex = paneIndex
        self.refreshRate = refreshRate
        self.currentThrottledFPS = initialThrottledFPS
        self.throttledFPSHistory.append(initialThrottledFPS)
    }

    func start() { startCalls += 1 }
    func stop() {
        stopCalls += 1
        onFrame = nil
        onFirstCompleteFrame = nil
        onPermissionDenied = nil
        onStopped = nil
        onConfigRestoreFailed = nil
    }
    func setThrottledFPS(_ fps: Double?) {
        currentThrottledFPS = fps
        throttledFPSHistory.append(fps)
    }
}

@MainActor
private final class SplitTestHarness {
    let display: PhysicalDisplay
    let virtuals = MockVirtualDisplaySet()
    let topology = MockTopology()
    var compositors: [MockCompositor] = []
    var canvases: [MockCanvasWindow] = []
    var captures: [MockPaneCapture] = []
    var failNextCompositor = false
    var physicalOnline = true
    var virtualsActive = true
    var screenRecordingGranted = true

    let manager: SplitManager

    init(
        config: VSplitConfig = VSplitConfig(),
        timing: SplitTiming = SplitTiming(
            readyMinDelay: 0.01,
            readyTimeout: 0.5,
            spaceEvacuationDelay: 0.015,
            firstFrameWatchdogTimeout: 0.5,
            stallRecoveryCooldown: 0.04,
            captureRetryFirstDelay: 0.01,
            captureRetryStepDelay: 0.02,
            captureRetryWindow: 5.0,
            wakeResumeDelay: 0.02,
            unlockResumeDelay: 0.02,
            wakeMissingRetryDelay: 0.03,
            lockPromotionRetryDelay: 0.02,
            postActivationVerifyDelay: 0.02,
            postActivationSecondVerifyDelay: 0.04,
            postResumeVerifyDelay: 0.02,
            postDeactivateRefreshDelay: 0.01,
            paneFocusHysteresisDelay: 0.02
        )
    ) {
        let disp = PhysicalDisplay(
            displayID: 100,
            uuid: "11111111-2222-3333-4444-555555555555",
            name: "Ultrawide 49 OLED",
            vendorID: 0x10AC,
            modelID: 0x4900,
            serialNumber: 1,
            isBuiltIn: false,
            bounds: CGRect(x: 0, y: 0, width: 5120, height: 1440),
            pointWidth: 5120,
            pointHeight: 1440,
            pixelWidth: 5120,
            pixelHeight: 1440,
            nativePixelWidth: 5120,
            nativePixelHeight: 1440,
            backingScale: 1,
            refreshRate: 120,
            sizeInMillimeters: CGSize(width: 1190, height: 335)
        )
        self.display = disp
        let srgb = CGColorSpaceCreateDeviceRGB()

        // Temporary bootstrap env; closures capture self weakly after super/init.
        var env = SplitRuntimeEnvironment.live
        env.registerSystemObservers = false
        env.enableCursorTrackers = false
        env.enableActivityAssertion = false
        env.persistConfig = false
        env.timing = timing

        // Use a box so closures can capture the harness before `manager` finishes init.
        let box = HarnessRefBox()
        env.hasScreenRecording = { box.harness?.screenRecordingGranted ?? true }
        env.hasAccessibility = { false }
        env.requestScreenRecording = {}
        env.enumeratePhysicalDisplays = { _ in
            guard let h = box.harness, h.physicalOnline else { return [] }
            return [h.display]
        }
        env.isDisplayOnline = { _ in box.harness?.physicalOnline ?? true }
        env.isDisplayActive = { _ in box.harness?.virtualsActive ?? true }
        env.displayColorSpace = { _ in srgb }
        env.makeVirtualDisplaySet = { [virtuals] in virtuals }
        env.makeTopology = { [topology] in topology }
        env.makeCompositor = { _, _, _, _, _ in
            guard let h = box.harness else { return nil }
            if h.failNextCompositor {
                h.failNextCompositor = false
                return nil
            }
            let comp = MockCompositor()
            h.compositors.append(comp)
            return comp
        }
        env.makeCanvasWindow = { _, _ in
            let win = MockCanvasWindow()
            box.harness?.canvases.append(win)
            return win
        }
        env.makePaneCapture = { vd, _, _, _, throttle in
            let cap = MockPaneCapture(paneIndex: vd.spec.index, refreshRate: vd.spec.refreshRate, initialThrottledFPS: throttle)
            box.harness?.captures.append(cap)
            return cap
        }

        self.manager = SplitManager(config: config, environment: env)
        box.harness = self
        self.manager.refreshDisplays()
    }

    var latestCompositor: MockCompositor? { compositors.last }

    @discardableResult
    func pump(until timeout: TimeInterval = 0.8, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    func sleepRunLoop(_ duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }
}

@MainActor
private final class HarnessRefBox {
    weak var harness: SplitTestHarness?
}

runTest("SplitManager rapid layout switches coalesce cleanly and isolate stale generations") {
    var cfg = VSplitConfig()
    cfg.adaptivePanePacing = true
    let h = SplitTestHarness(config: cfg)
    h.virtuals.readyDelay = 0.025

    // Fire 4 overlapping layout activations back-to-back before earlier readiness/evacuation callbacks complete.
    h.manager.activate(display: h.display, layout: .even2, saveProfile: true)
    h.manager.activate(display: h.display, layout: .wideLeft, saveProfile: true)
    h.manager.activate(display: h.display, layout: .even3, saveProfile: true)
    h.manager.activate(display: h.display, layout: .quad2x2, saveProfile: true)

    let becameActive = h.pump(until: 1.0) {
        if case .active(let info) = h.manager.state {
            return info.layout == .quad2x2
        }
        return false
    }
    check(becameActive, "rapid switches settled on final quad2x2 layout")
    if case .active(let info) = h.manager.state {
        check(info.panes.count == 4, "quad2x2 has 4 active panes")
        check(Set(h.virtuals.handles.map(\.slot)).count == 4, "all 4 active virtual displays occupy distinct EDID slots")
        check(h.manager.activeCompositorBackend == .direct, "reports Direct compositor backend")
        check(h.manager.paneTargetRefreshRates == [120, 60, 60, 60], "adaptive pane pacing keeps active pane 0 at 120Hz and caps panes 1-3 at 60Hz")
        check(h.compositors.count == 1, "stale generations never spawned intermediate compositors")
        check(h.captures.count == 4, "only final 4 capture streams started")
    }
    h.latestCompositor?.onPanesPresented?(0b1111)
    h.sleepRunLoop(0.05)

    // Verify DiagnosticsExporter includes backend, per-pane targetHz, and redacts raw UUIDs.
    let report = DiagnosticsExporter.generateReport(manager: h.manager, logLines: ["2026-12-29 12:00:00.000 [INFO] test /Users/bob/file"])
    check(report.contains("backend=Direct"), "diagnostics report contains Direct backend")
    check(report.contains("targetHz=120") && report.contains("targetHz=60"), "diagnostics report contains per-pane target Hz")
    check(!report.contains("11111111-2222-3333-4444-555555555555"), "diagnostics report redacts display UUID")
    check(!report.contains("/Users/bob"), "diagnostics report redacts log user path")

    h.manager.shutdown()
}

runTest("SplitManager sleep -> lock -> display wake -> unlock performs deferred lock promotion and clean resume") {
    let h = SplitTestHarness()
    h.manager.activate(display: h.display, layout: .even2, saveProfile: true)
    check(h.pump(until: 1.0) { h.manager.state.isActive }, "initial 50/50 split activated")
    h.latestCompositor?.onPanesPresented?(0b11)
    h.sleepRunLoop(0.02)

    let prevApplyCalls = h.topology.applyCalls
    let prevCompositors = h.compositors.count

    // 1. Display sleeps -> capture/compositor/canvas stop, virtual displays stay alive.
    h.manager.handlePauseEvent(.displaySleep)
    check(h.manager.state.isActive, "session stays .active while paused for display sleep")
    check(h.compositors.last?.stopCalls == 1, "compositor stopped on display sleep")
    check(h.canvases.last?.hideAndCloseCalls == 1, "canvas hidden and closed on display sleep")
    check(h.virtuals.destroyCalls == 0, "virtual displays preserved across sleep")

    // 2. Screen locks while display is asleep -> lock promotion is deferred (`isPendingLockPromotion == true`).
    h.manager.handlePauseEvent(.screenLock)
    check(h.topology.promoteCalls == 0, "does not attempt CoreGraphics lock promotion while display is asleep")
    check(h.manager.isPendingLockPromotion, "records pendingLockPromotion for display wake")

    // 3. Display wakes while screen is STILL locked -> promotes physical display for loginwindow without restarting capture.
    h.manager.handleResumeEvent(.displayWake)
    check(h.topology.promoteCalls == 1, "deferred lock promotion ran on display wake while locked")
    check(h.topology.wasPromotedForLock, "topology recorded lock promotion")
    check(!h.manager.isPendingLockPromotion, "pendingLockPromotion cleared after promotion")
    h.sleepRunLoop(0.05)
    check(h.compositors.count == prevCompositors, "does not restart compositor while screen is still locked")

    // 4. User unlocks -> re-applies split topology and restarts capture + compositor cleanly.
    h.manager.handleResumeEvent(.screenUnlock)
    let resumed = h.pump(until: 1.0) { h.compositors.count == prevCompositors + 1 }
    check(resumed, "compositor restarted after unlock")
    check(h.topology.applyCalls > prevApplyCalls, "split topology re-applied after lock promotion")
    check(!h.topology.wasPromotedForLock, "lock promotion cleared after split arrangement re-applied")
    check(h.manager.state.isActive, "split remains active after unlock")
    h.latestCompositor?.onPanesPresented?(0b11)
    h.manager.shutdown()
}

runTest("SplitManager stall recovery escalates Stage 1 -> Stage 2 -> Stage 3 and resets on frame recovery") {
    let h = SplitTestHarness()
    h.manager.activate(display: h.display, layout: .even2, saveProfile: false)
    check(h.pump(until: 1.0) { h.manager.state.isActive }, "split activated for stall test")
    h.latestCompositor?.onPanesPresented?(0b11)
    h.sleepRunLoop(0.02)

    // Stage 1: stall triggers canvas sync + redraw + capture stream refresh (no compositor rebuild).
    let capturesBefore = h.captures.count
    h.latestCompositor?.onPipelineStall?()
    check(h.pump(until: 0.5) { h.captures.count == capturesBefore + 2 }, "Stage 1 stall restarted capture streams in-place")
    check(h.compositors.count == 1, "Stage 1 stall did not rebuild compositor")
    check((h.latestCompositor?.forceRedrawCalls ?? 0) >= 1, "Stage 1 stall triggered forceRedraw")

    // Presenting frames resets stall attempt counter so a later stall starts back at Stage 1 instead of Stage 2.
    h.latestCompositor?.onPanesPresented?(0b11)
    h.sleepRunLoop(0.06) // > stallRecoveryCooldown (0.04s)
    let capturesAfterReset = h.captures.count
    h.latestCompositor?.onPipelineStall?()
    check(h.pump(until: 0.5) { h.captures.count == capturesAfterReset + 2 }, "post-recovery stall restarted at Stage 1")
    check(h.compositors.count == 1, "post-recovery stall did not jump to Stage 2")

    // Stage 2: persistent stall without presented frames rebuilds compositor + canvas after cooldown.
    h.sleepRunLoop(0.06)
    h.latestCompositor?.onPipelineStall?()
    check(h.pump(until: 0.5) { h.compositors.count == 2 }, "Stage 2 stall rebuilt compositor")
    check(h.canvases.count == 2, "Stage 2 stall rebuilt canvas window")
    check(h.manager.state.isActive, "remains active after Stage 2 rebuild")

    // Stage 3: stall persisting across rebuild cleanly deactivates and restores physical monitor.
    h.sleepRunLoop(0.06)
    h.latestCompositor?.onPipelineStall?()
    let deactivated = h.pump(until: 0.5) {
        if case .error = h.manager.state { return true }
        return false
    }
    check(deactivated, "Stage 3 persistent stall deactivated with error state")
    check(h.virtuals.handles.isEmpty, "Stage 3 destroyed virtual displays")
    check(h.topology.restoreCalls >= 1, "Stage 3 restored physical display origin")
    h.manager.shutdown()
}

runTest("SplitManager creation, topology, compositor failure, and blackout watchdog roll back cleanly") {
    // 1. Virtual display creation failure -> rolls back cleanly without persisting profile.
    let h1 = SplitTestHarness()
    h1.virtuals.shouldFailNextCreate = true
    h1.manager.activate(display: h1.display, layout: .even2, saveProfile: true)
    if case .error = h1.manager.state {
        check(true, "virtual display failure sets .error state")
    } else {
        check(false, "expected .error state on virtual display creation failure")
    }
    check(h1.topology.restoreCalls == 1, "virtual display failure restores physical origin")
    check(h1.manager.config.profiles[h1.display.uuid] == nil, "does not persist profile on failed creation")
    h1.manager.shutdown()

    // 2. Topology arrangement failure -> destroys virtuals and restores physical origin.
    let h2 = SplitTestHarness()
    h2.topology.shouldFailArrangement = true
    h2.manager.activate(display: h2.display, layout: .even2, saveProfile: true)
    check(h2.pump(until: 0.8) {
        if case .error = h2.manager.state { return true }
        return false
    }, "topology failure sets .error state")
    check(h2.virtuals.handles.isEmpty, "topology failure destroys virtual displays")
    check(h2.topology.restoreCalls >= 1, "topology failure restores physical origin")
    check(h2.manager.config.profiles[h2.display.uuid] == nil, "does not persist profile on topology failure")
    h2.manager.shutdown()

    // 3. Pipeline restart compositor failure (e.g. switching Direct -> Metal fails) -> full rollback.
    let h3 = SplitTestHarness()
    h3.manager.activate(display: h3.display, layout: .even2, saveProfile: false)
    check(h3.pump(until: 0.8) { h3.manager.state.isActive }, "initial split active before pipeline restart test")
    h3.latestCompositor?.onPanesPresented?(0b11)
    h3.failNextCompositor = true
    h3.manager.updateConfig { $0.useDirectSurfaceCompositor = false }
    if case .error = h3.manager.state {
        check(true, "failed pipeline restart transitions to .error")
    } else {
        check(false, "expected .error when compositor rebuild fails")
    }
    check(h3.virtuals.handles.isEmpty, "failed pipeline restart destroys virtual displays")
    check(h3.topology.restoreCalls >= 1, "failed pipeline restart restores physical display")
    h3.manager.shutdown()

    // 4. Blackout watchdog fires when panes never present frames -> auto-deactivates safely.
    var watchdogTiming = SplitTiming.live
    watchdogTiming.readyMinDelay = 0.01
    watchdogTiming.spaceEvacuationDelay = 0.01
    watchdogTiming.firstFrameWatchdogTimeout = 0.08
    watchdogTiming.postActivationVerifyDelay = 0.02
    watchdogTiming.postActivationSecondVerifyDelay = 0.04
    watchdogTiming.postDeactivateRefreshDelay = 0.01
    let h4 = SplitTestHarness(timing: watchdogTiming)
    h4.manager.activate(display: h4.display, layout: .even2, saveProfile: false)
    check(h4.pump(until: 0.5) { h4.manager.state.isActive }, "split initially active before watchdog fires")
    // Deliberately never call onPanesPresented -> watchdog should deactivate automatically.
    let watchdogFired = h4.pump(until: 0.5) {
        if case .error = h4.manager.state { return true }
        return false
    }
    check(watchdogFired, "blackout watchdog deactivated session when panes failed to present")
    check(h4.virtuals.handles.isEmpty, "blackout watchdog destroyed virtual displays")
    check(h4.topology.restoreCalls >= 1, "blackout watchdog restored physical display")
    h4.manager.shutdown()
}

MainActor.assumeIsolated {
    print("Result: \(passed) assertions passed, \(failures) failed.")
    exit(failures == 0 ? 0 : 1)
}
