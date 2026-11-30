// Harness for the pure jail geometry (JailMath.swift): the rect clamp,
// the click corner projection, radius capping, title-bar shrink, the
// title-bar inference rules, the display-mode classification, and the
// window-server fallback's window selection. Pure functions, no AX, no
// windows.
//
// Build and run: make test

import CoreGraphics
import Foundation

var passed = 0
var failed = 0

func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else {
        failed += 1
        let text = detail()
        print("FAIL: \(name)\(text.isEmpty ? "" : ": " + text)")
    }
}

func checkEq<T: Equatable>(_ got: T, _ want: T, _ name: String) {
    check(got == want, name, "got \(got), want \(want)")
}

@main
struct JailMathTests {
    static func main() {
        rectClampTests()
        cornerTests()
        radiusTests()
        titleBarTests()
        windowModeTests()
        jailClampTests()
        fallbackWindowTests()
        resizeZoneTests()
        clickShiftTests()
        cornerRadiusTests()
        handMotionTests()
        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func rectClampTests() {
        let c = Clamp(rect: CGRect(x: 0, y: 0, width: 100, height: 100),
                      titleBar: 0, cornerRadius: 10)
        checkEq(c.clamped(CGPoint(x: 50, y: 50)), CGPoint(x: 50, y: 50),
                "point inside the rect is unchanged")
        // Beyond one edge but not past an arc centre: plain rect clamp, no
        // corner projection.
        checkEq(c.clamped(CGPoint(x: 150, y: 50)), CGPoint(x: 100, y: 50),
                "edge overshoot clamps to the edge")
        checkEq(c.clamped(CGPoint(x: 50, y: -20)), CGPoint(x: 50, y: 0),
                "top overshoot clamps to the top")
        // On the rect corner but inside the arc's quadrant guard on one axis.
        checkEq(c.clampedClick(CGPoint(x: 95, y: 50)), CGPoint(x: 95, y: 50),
                "point between the arc centres stays put")
    }

    static func cornerTests() {
        let c = Clamp(rect: CGRect(x: 0, y: 0, width: 100, height: 100),
                      titleBar: 0, cornerRadius: 10)
        // (200,200) rect-clamps to (100,100); bottom-right arc centre is
        // (90,90), d = 10*sqrt(2), projection lands at 90 + 10/sqrt(2) each
        // axis = 97.07, rounded to nearest.
        checkEq(c.clampedClick(CGPoint(x: 200, y: 200)), CGPoint(x: 97, y: 97),
                "bottom-right corner projects onto the arc")
        checkEq(c.clampedClick(CGPoint(x: -200, y: 200)), CGPoint(x: 3, y: 97),
                "bottom-left corner projects onto the arc")
        checkEq(c.clampedClick(CGPoint(x: 200, y: -200)), CGPoint(x: 97, y: 3),
                "top-right corner projects onto the arc")
        checkEq(c.clampedClick(CGPoint(x: -200, y: -200)), CGPoint(x: 3, y: 3),
                "top-left corner projects onto the arc")
        checkEq(c.clamped(CGPoint(x: 200, y: 200)), CGPoint(x: 100, y: 100),
                "the cursor itself reaches the rect corner for edge panning")
        // Just inside the arc: distance to the centre under the radius.
        checkEq(c.clampedClick(CGPoint(x: 93, y: 93)), CGPoint(x: 93, y: 93),
                "point inside the arc is unchanged")
    }

    static func radiusTests() {
        // Radius 0 disables the corner projection entirely.
        let square = CGRect(x: 0, y: 0, width: 100, height: 100)
        let flat = Clamp(rect: square, titleBar: 0, cornerRadius: 0)
        checkEq(flat.clampedClick(CGPoint(x: -5, y: -5)), CGPoint(x: 0, y: 0),
                "radius 0 keeps the sharp rect corner")

        // A radius beyond half the shorter side caps there: the two arc
        // centres must fit inside the rect.
        let wide = Clamp(rect: CGRect(x: 0, y: 0, width: 100, height: 40),
                         titleBar: 0, cornerRadius: 200)
        checkEq(wide.topRadius, 20, "radius caps at half the shorter side (top)")
        checkEq(wide.bottomRadius, 20, "radius caps at half the shorter side (bottom)")

        // The top arcs shrink by the title bar the rect already excludes.
        let shrunk = Clamp(rect: square, titleBar: 6, cornerRadius: 20)
        checkEq(shrunk.topRadius, 14, "top radius shrinks by the title bar")
        checkEq(shrunk.bottomRadius, 20, "bottom radius keeps the full radius")

        // A title bar taller than the radius zeroes the top arcs, never
        // negative.
        let zeroed = Clamp(rect: square, titleBar: 30, cornerRadius: 10)
        checkEq(zeroed.topRadius, 0, "title bar beyond the radius zeroes the top")
        checkEq(zeroed.clampedClick(CGPoint(x: -5, y: -5)), CGPoint(x: 0, y: 0),
                "zeroed top radius keeps the sharp top corner")
        checkEq(zeroed.clampedClick(CGPoint(x: 200, y: 200)), CGPoint(x: 97, y: 97),
                "bottom corner still projects with a zeroed top")
    }

    static func titleBarTests() {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 480)
        // Close button height plus twice its top inset: 12 + 2*6 = 24.
        checkEq(inferredTitleBarHeight(
                    closeButton: CGRect(x: 8, y: 6, width: 12, height: 12),
                    frame: frame),
                24, "close button measures the title bar")
        // No close button: 480 - 800*(9/16) = 30, inside the 16...45 band.
        checkEq(inferredTitleBarHeight(closeButton: nil, frame: frame),
                30, "16:9 ratio table infers the leftover height")
        // A bad AX read (bar taller than plausible) falls through to ratios.
        checkEq(inferredTitleBarHeight(
                    closeButton: CGRect(x: 8, y: 10, width: 12, height: 100),
                    frame: frame),
                30, "implausible close button falls back to ratios")
        // A non-positive measurement falls through too.
        checkEq(inferredTitleBarHeight(
                    closeButton: CGRect(x: 8, y: -3, width: 12, height: 4),
                    frame: frame),
                30, "non-positive close-button measurement falls back")
        // No ratio matches a square window: no title bar inferred.
        checkEq(inferredTitleBarHeight(
                    closeButton: nil,
                    frame: CGRect(x: 0, y: 0, width: 800, height: 800)),
                0, "no matching ratio infers no title bar")
    }

    static func windowModeTests() {
        func mode(standard: Bool = false, closeButton: Bool = false,
                  fullScreen: Bool = false) -> WindowMode {
            windowMode(standardWindow: standard, hasCloseButton: closeButton,
                       fullScreen: fullScreen)
        }
        // Borderless as League draws it: no chrome of any kind. Size plays no
        // part, so a bare window at the display's size is jailed too.
        checkEq(mode(), .borderless, "no chrome is borderless")
        checkEq(mode(standard: true, closeButton: true), .windowed,
                "standard subrole with a close button is windowed")
        checkEq(mode(standard: true), .windowed, "standard subrole alone is windowed")
        checkEq(mode(closeButton: true), .windowed, "close button alone is windowed")
        checkEq(mode(standard: true, closeButton: true, fullScreen: true), .fullscreen,
                "AX fullscreen flag outranks chrome")
        checkEq(mode(fullScreen: true), .fullscreen, "AX fullscreen flag alone is fullscreen")
    }

    static func handMotionTests() {
        // A warp the window server applied moves the raw location, and the
        // same displacement rides in the raw delta.
        let afterWarp = handMotion(raw: CGPoint(x: -56, y: -3), location: CGPoint(x: 2234, y: 1414),
                                   previous: CGPoint(x: 2289, y: 1417), button: false)
        checkEq(afterWarp, CGPoint(x: -1, y: 0), "a move carrying a warp yields only the hand's motion")
        // Events queued before the warp landed keep the old location and carry
        // no fold, so the whole delta is hand motion.
        let queued = handMotion(raw: CGPoint(x: -4, y: 0), location: CGPoint(x: 2293, y: 1417),
                                previous: CGPoint(x: 2293, y: 1417), button: false)
        checkEq(queued, CGPoint(x: -4, y: 0), "a move queued before a warp keeps its full delta")
        let still = handMotion(raw: .zero, location: CGPoint(x: 900, y: 500),
                               previous: CGPoint(x: 900, y: 500), button: true)
        checkEq(still, CGPoint.zero, "a still click does not move the cursor")
        let carried = handMotion(raw: CGPoint(x: 0, y: 2), location: CGPoint(x: 900, y: 502),
                                 previous: CGPoint(x: 900, y: 500), button: true)
        checkEq(carried, CGPoint.zero, "a click carrying a warp does not move the cursor")
    }

    // The jail's arc comes from the window server's corner radii. Before
    // macOS 26 every standard window used one radius, and a newer release
    // without the call falls back to a value that covers its larger corners.
    static func cornerRadiusTests() {
        checkEq(cornerRadius(fromRadii: [12, 12, 12, 12]), 12, "uniform radii read as is")
        checkEq(cornerRadius(fromRadii: [10, 12, 10, 16]), 16,
                "the largest corner wins, so no corner lets a click through")
        checkEq(cornerRadius(fromRadii: [0, 0, 0, 0]), 0, "square radii read as zero")
        checkEq(cornerRadius(fromRadii: []), nil, "no radii is no measurement")
        checkEq(windowedCornerRadius(measured: 12, macOSMajor: 26), 12, "a measured radius is used")
        checkEq(windowedCornerRadius(measured: nil, macOSMajor: 13), 10, "macOS 13 windows round at 10")
        checkEq(windowedCornerRadius(measured: nil, macOSMajor: 15), 10, "macOS 15 windows round at 10")
        checkEq(windowedCornerRadius(measured: nil, macOSMajor: 26), 18, "macOS 26 without a measurement uses 18")
        checkEq(windowedCornerRadius(measured: 0, macOSMajor: 26), 18,
                "a zero reading falls back, so corner clicks stay on the window")
    }

    static func jailClampTests() {
        let frame = CGRect(x: 640, y: 360, width: 1920, height: 1080)
        let closeButton = CGRect(x: 648, y: 366, width: 12, height: 12)
        // Borderless: the plain frame less the inset, no title bar, no arcs,
        // whatever the close button read said.
        let bare = jailClamp(mode: .borderless, frame: frame, closeButton: closeButton,
                             cornerRadius: 18)
        checkEq(bare?.rect, CGRect(x: 641, y: 361, width: 1918, height: 1078),
                "borderless keeps the whole frame less the inset")
        checkEq(bare?.topRadius, 0, "borderless has no top arcs")
        checkEq(bare?.bottomRadius, 0, "borderless has no bottom arcs")
        // Windowed: the close button measures a 24 point bar (12 + 2*6), which
        // comes off the top; the radius applies, shrunk at the top by the bar.
        let chrome = jailClamp(mode: .windowed, frame: frame, closeButton: closeButton,
                               cornerRadius: 18)
        checkEq(chrome?.rect, CGRect(x: 641, y: 385, width: 1918, height: 1054),
                "windowed carves out the title bar")
        checkEq(chrome?.bottomRadius, 18, "windowed keeps the corner radius")
        checkEq(chrome?.topRadius, 0, "windowed zeroes top arcs under the bar")
        // A radius past the bar keeps the difference at the top: a 30 point
        // bar (14 + 2*8) off a 60 point radius.
        let deep = jailClamp(mode: .windowed, frame: frame,
                             closeButton: CGRect(x: 648, y: 368, width: 14, height: 14),
                             cornerRadius: 60)
        checkEq(deep?.topRadius, 30, "windowed shrinks the top arcs by the bar")
        checkEq(deep?.bottomRadius, 60, "windowed keeps the bottom radius")
        // A frame too thin to inset yields nothing rather than CGRect.null.
        check(jailClamp(mode: .borderless, frame: CGRect(x: 0, y: 0, width: 1, height: 100),
                        closeButton: nil, cornerRadius: 18) == nil,
              "a frame too thin to inset yields no clamp")
    }

    // The window-server fallback (fallbackWindow): the jail's measurement
    // when the Accessibility read fails, pure over what
    // CGWindowListCopyWindowInfo reports and the display frames.
    static func fallbackWindowTests() {
        let display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let second = CGRect(x: 2560, y: 0, width: 1920, height: 1080)
        let displays = [display, second]
        func entry(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                   layer: Int = 0) -> WindowListEntry {
            WindowListEntry(bounds: CGRect(x: x, y: y, width: w, height: h), layer: layer)
        }

        checkEq(fallbackWindow(entries: [], displays: displays), .none,
                "no windows yields nothing")
        // Anything under 200 points on a side is chrome, a tooltip, or a
        // splash, never the game's surface.
        checkEq(fallbackWindow(entries: [entry(100, 100, 199, 600), entry(0, 0, 600, 199)],
                               displays: displays),
                .none, "windows under the size floor are ignored")
        // The largest window wins, whatever its order in the list.
        checkEq(fallbackWindow(entries: [entry(10, 10, 300, 250), entry(640, 360, 1280, 720)],
                               displays: displays),
                .window(mode: .windowed, frame: CGRect(x: 640, y: 360, width: 1280, height: 720)),
                "the largest window is the game's")
        // A window past the floor on one side but not the other never beats a
        // qualifying one, however wide it is.
        checkEq(fallbackWindow(entries: [entry(0, 0, 2000, 150), entry(0, 200, 400, 300)],
                               displays: displays),
                .window(mode: .windowed, frame: CGRect(x: 0, y: 200, width: 400, height: 300)),
                "a wide strip does not outrank a real window")
        // Equal areas: the list is front to back, so the earlier entry is the
        // one in front.
        checkEq(fallbackWindow(entries: [entry(0, 0, 800, 600), entry(100, 100, 800, 600)],
                               displays: displays),
                .window(mode: .windowed, frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                "an area tie keeps the frontmost window")
        // Layer 0 is a normal window with macOS chrome; anything else (League's
        // borderless window sits at level 1000) is bare.
        checkEq(fallbackWindow(entries: [entry(320, 180, 1920, 1080, layer: 1000)],
                               displays: displays),
                .window(mode: .borderless, frame: CGRect(x: 320, y: 180, width: 1920, height: 1080)),
                "a window off layer 0 is borderless")
        // A window covering a display exactly cannot be told from native
        // fullscreen without Accessibility, so the jail releases.
        checkEq(fallbackWindow(entries: [entry(0, 0, 2560, 1440, layer: 1000)], displays: displays),
                .fullscreen, "a display-sized window on the main display releases")
        checkEq(fallbackWindow(entries: [entry(2560, 0, 1920, 1080)], displays: displays),
                .fullscreen, "a display-sized window on a second display releases")
        // Display-sized on one side only is a big window, not fullscreen.
        checkEq(fallbackWindow(entries: [entry(0, 0, 2560, 1400)], displays: displays),
                .window(mode: .windowed, frame: CGRect(x: 0, y: 0, width: 2560, height: 1400)),
                "a window one side short of the display is still a window")
    }

    // The AppKit resize-zone settings resolve against the built-in values
    // (border 3, corner 12, SE 15, SW/NW/NE inheriting the corner size).
    static func resizeZoneTests() {
        func z(_ border: Double?, _ corner: Double?, nw: Double? = nil, ne: Double? = nil,
               sw: Double? = nil, se: Double? = nil) -> ResizeZones {
            resizeZones(border: border, corner: corner, cornerNW: nw, cornerNE: ne,
                        cornerSW: sw, cornerSE: se)
        }
        checkEq(z(nil, nil),
                ResizeZones(border: 3, topLeft: 12, topRight: 12, bottomLeft: 12, bottomRight: 15),
                "unset keys use the built-ins")
        checkEq(z(0, 0, se: 0), ResizeZones.none, "zeroed keys leave no zones")
        checkEq(z(nil, 20),
                ResizeZones(border: 3, topLeft: 20, topRight: 20, bottomLeft: 20, bottomRight: 15),
                "NW, NE and SW inherit the corner size, SE keeps its own built-in")
        checkEq(z(nil, nil, nw: 5, ne: 6, sw: 8, se: -1),
                ResizeZones(border: 3, topLeft: 5, topRight: 6, bottomLeft: 8, bottomRight: 12),
                "explicit corners win and a negative SE inherits the corner size")
        checkEq(z(-5, -1),
                ResizeZones(border: 3, topLeft: 12, topRight: 12, bottomLeft: 12, bottomRight: 15),
                "a negative border or corner falls back to the built-in")
        checkEq(ResizeZones.none,
                ResizeZones(border: 0, topLeft: 0, topRight: 0, bottomLeft: 0, bottomRight: 0),
                "none is all zero")
    }

    // A window whose content element spans the whole frame draws its own top
    // bar under the traffic lights (Battle.net, Chrome), so there is no title
    // bar to exclude.
    // Clicks move just past AppKit's resize hit map (measured on macOS 26.3,
    // window coordinates with y up): side bands x < border and x >= width -
    // border, bottom band y <= border, corner squares x < s (or >= width - s)
    // with y <= s. In the jail's y-down global coordinates the last row
    // inside a bottom zone of size n is maxY - n, so the exit is maxY - n - 1.
    static func clickShiftTests() {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let zones = resizeZones(border: nil, corner: nil, cornerNW: nil, cornerNE: nil,
                                cornerSW: nil, cornerSE: nil)
        let c = Clamp(rect: frame.insetBy(dx: 1, dy: 1), titleBar: 0, cornerRadius: 0,
                      frame: frame, zones: zones)
        checkEq(c.clamped(CGPoint(x: 400, y: 9000)), CGPoint(x: 400, y: 599),
                "the cursor still reaches the bottom edge")
        checkEq(c.clampedClick(CGPoint(x: 400, y: 300)), CGPoint(x: 400, y: 300),
                "a click away from the edges is untouched")
        checkEq(c.clampedClick(CGPoint(x: 400, y: 9000)), CGPoint(x: 400, y: 596),
                "a bottom-edge click lands above the 4 row bottom band")
        checkEq(c.clampedClick(CGPoint(x: -50, y: 300)), CGPoint(x: 3, y: 300),
                "a left-edge click lands right of the 3 point band")
        checkEq(c.clampedClick(CGPoint(x: 9000, y: 300)), CGPoint(x: 796, y: 300),
                "a right-edge click lands left of the 3 point band")
        checkEq(c.clampedClick(CGPoint(x: 12, y: 596)), CGPoint(x: 12, y: 596),
                "a point just outside the bottom-left square and the bottom band is untouched")
        // Bottom-left square is 12 wide: from (1, 599) leaving along x costs
        // 11, along y (to 587) costs 12, so x wins, then the bottom band.
        checkEq(c.clampedClick(CGPoint(x: -50, y: 9000)), CGPoint(x: 12, y: 596),
                "a bottom-left corner click leaves the square along the nearer axis")
        // Near the square's top: leaving along y is cheaper.
        checkEq(c.clampedClick(CGPoint(x: 5, y: 589)), CGPoint(x: 5, y: 587),
                "a click high in the bottom-left square leaves upward")
        // Bottom-right square is 15: from (799, 599) both exits cost 15; a tie
        // goes to x, then the bottom band.
        checkEq(c.clampedClick(CGPoint(x: 9000, y: 9000)), CGPoint(x: 784, y: 596),
                "a bottom-right corner click leaves the square, a tie moving along x")
        // Top band and top squares, reachable when nothing excludes a title
        // bar: rows y < minY + n are inside, so the exit is minY + n.
        checkEq(c.clampedClick(CGPoint(x: 400, y: -50)), CGPoint(x: 400, y: 3),
                "a top-edge click lands below the 3 row top band")
        // Top-left square is 12: from (1, 1) both exits cost 11, a tie moves
        // along x, then the top band.
        checkEq(c.clampedClick(CGPoint(x: -50, y: -50)), CGPoint(x: 12, y: 3),
                "a top-left corner click leaves the square")
        // Top-right square is 12: from (799, 1) x costs 12 (to 787), y costs
        // 11 (to 12), so y wins, then the right band.
        checkEq(c.clampedClick(CGPoint(x: 9000, y: -50)), CGPoint(x: 796, y: 12),
                "a top-right corner click leaves the square along the nearer axis")

        // The band click slop compares shifted points, so jitter inside a
        // corner square must not move the shifted press.
        checkEq(c.clampedClick(CGPoint(x: 2, y: 1)), c.clampedClick(CGPoint(x: 1, y: 1)),
                "jitter inside a corner square keeps the shifted press")

        let zeroed = Clamp(rect: frame.insetBy(dx: 1, dy: 1), titleBar: 0, cornerRadius: 0,
                           frame: frame, zones: .none)
        for p in [CGPoint(x: -50, y: 9000), CGPoint(x: 9000, y: 300), CGPoint(x: 400, y: 9000)] {
            checkEq(zeroed.clampedClick(p), zeroed.clamped(p), "no zones: clicks reach the edge at \(p)")
        }
        let plain = Clamp(rect: frame, titleBar: 0, cornerRadius: 0)
        checkEq(plain.clampedClick(CGPoint(x: 9000, y: 9000)), CGPoint(x: 800, y: 600),
                "a clamp built without zones never shifts clicks")
        // A window too small for the shift keeps the cursor-clamped point.
        let tinyFrame = CGRect(x: 0, y: 0, width: 10, height: 10)
        let tiny = Clamp(rect: tinyFrame.insetBy(dx: 1, dy: 1), titleBar: 0, cornerRadius: 0,
                         frame: tinyFrame, zones: zones)
        let tp = CGPoint(x: 9000, y: 9000)
        checkEq(tiny.clampedClick(tp), tiny.clamped(tp), "a shift that leaves the clamp is dropped")

        // jailClamp passes zones through only in windowed mode.
        let gameFrame = CGRect(x: 640, y: 360, width: 1920, height: 1080)
        let bottomMid = CGPoint(x: 1600, y: 9000)
        let bare = jailClamp(mode: .borderless, frame: gameFrame, closeButton: nil,
                             cornerRadius: 18, zones: zones)
        checkEq(bare?.clampedClick(bottomMid), bare?.clamped(bottomMid),
                "borderless ignores resize zones")
        let chrome = jailClamp(mode: .windowed, frame: gameFrame,
                               closeButton: CGRect(x: 648, y: 366, width: 12, height: 12),
                               cornerRadius: 18, zones: zones)
        checkEq(chrome?.clampedClick(bottomMid), CGPoint(x: 1600, y: 1440 - 4),
                "windowed shifts bottom clicks off the band")
        let topMid = CGPoint(x: 1600, y: -50)
        checkEq(chrome?.clampedClick(topMid), chrome?.clamped(topMid),
                "below a title bar the top zones never trigger")
        // A window drawing its own top bar: no title bar comes off, the top
        // corners keep the full radius, and top clicks leave the top band.
        let own = jailClamp(mode: .windowed, frame: gameFrame,
                            closeButton: CGRect(x: 648, y: 366, width: 12, height: 12),
                            cornerRadius: 18, zones: zones, ownTitleBar: true)
        checkEq(own?.rect, CGRect(x: 641, y: 361, width: 1918, height: 1078),
                "an own title bar keeps the whole frame less the inset")
        checkEq(own?.topRadius, 18, "an own title bar keeps the top radius")
        checkEq(own?.clampedClick(topMid), CGPoint(x: 1600, y: 363),
                "an own title bar shifts top clicks off the band")
        // The hidden native bar still drags and double-click minimizes, over
        // the strip the close button measures (24 points here).
        check(own?.inDragBand(CGPoint(x: 1600, y: 361)) == true,
              "the top row of an own title bar is in the drag band")
        check(own?.inDragBand(CGPoint(x: 1600, y: 383)) == true,
              "the last row of the measured bar is in the drag band")
        check(own?.inDragBand(CGPoint(x: 1600, y: 384)) == false,
              "below the measured bar is content")
        check(chrome?.inDragBand(chrome!.clamped(topMid)) == false,
              "a real title bar is excluded, so no drag band remains")
        check(bare?.inDragBand(bare!.clamped(topMid)) == false,
              "borderless has no drag band")
        let fixed = jailClamp(mode: .windowed, frame: gameFrame,
                              closeButton: CGRect(x: 648, y: 366, width: 12, height: 12),
                              cornerRadius: 18, zones: .none)
        checkEq(fixed?.clampedClick(bottomMid), fixed?.clamped(bottomMid),
                "a non-resizable windowed game gets no shift")
    }
}
