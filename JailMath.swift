// Pure jail geometry: the rect clamp and its rounded click corners, the
// title-bar inference, and the display-mode classification. CoreGraphics-only
// (no AppKit, no AX) so the test harness can pin the corner projection,
// ratio-table math, and mode rules. The AX measurement and engagement state
// live in Jail.swift.

import CoreGraphics
import Foundation

// Fallback title-bar inference: common windowed aspect ratios. The title bar
// is the window height left over above the content. Ratio gaps exceed the
// accepted band at any playable width, so at most one matches.
let contentRatios: [CGFloat] = [9.0 / 16.0, 10.0 / 16.0, 3.0 / 4.0, 4.0 / 5.0]

func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
    return min(max(v, lo), hi)
}

// A warp's displacement folds into the next movement's raw delta, so a move
// subtracts it to leave the hand's motion. A press or release carries no hand
// motion and only sometimes carries the fold: one that does consumes it, one
// that does not leaves it for the next move. Subtracting a fold the click
// never carried would move a still cursor on every click.
func handMotion(raw: CGPoint, pendingWarp: CGPoint, button: Bool) -> (motion: CGPoint, unconsumed: CGPoint) {
    guard button else {
        return (CGPoint(x: raw.x - pendingWarp.x, y: raw.y - pendingWarp.y), .zero)
    }
    let carried = abs(raw.x - pendingWarp.x) < 0.5 && abs(raw.y - pendingWarp.y) < 0.5
    return (.zero, carried ? .zero : pendingWarp)
}

// The largest corner keeps the clamp inside every rounded edge.
func cornerRadius(fromRadii radii: [CGFloat]) -> CGFloat? {
    radii.max()
}

// A windowed game always has rounded corners, so a zero reading came from
// another window at the same frame or a failed read, and square corners
// would let corner clicks through to the app behind. Without a usable
// reading: before macOS 26 every standard window rounded at 10, and on 26
// and later 18 covers the common window radii.
func windowedCornerRadius(measured: CGFloat?, macOSMajor: Int) -> CGFloat {
    if let measured, measured > 0 { return measured }
    return macOSMajor < 26 ? 10 : 18
}

// Resize hit zones are measured from the full window frame, not the cursor clamp.
struct ResizeZones: Equatable {
    let border: CGFloat
    let topLeft: CGFloat
    let topRight: CGFloat
    let bottomLeft: CGFloat
    let bottomRight: CGFloat

    static let none = ResizeZones(border: 0, topLeft: 0, topRight: 0, bottomLeft: 0, bottomRight: 0)
}

// AppKit's resize-zone settings (AppleEdgeResize* defaults) resolved against
// its built-ins: border 3, corner 12, SE 15. NW, NE and SW inherit the shared
// corner, as do negative corner overrides. Square zones conservatively cover
// rounded resize corners.
func resizeZones(border: Double?, corner: Double?, cornerNW: Double?,
                 cornerNE: Double?, cornerSW: Double?, cornerSE: Double?) -> ResizeZones {
    let b = border ?? 3
    let c = corner ?? 12
    let resolvedCorner = c < 0 ? 12 : c
    let nw = cornerNW ?? -1
    let ne = cornerNE ?? -1
    let sw = cornerSW ?? -1
    let se = cornerSE ?? 15
    return ResizeZones(border: CGFloat(b < 0 ? 3 : b),
                       topLeft: CGFloat(nw < 0 ? resolvedCorner : nw),
                       topRight: CGFloat(ne < 0 ? resolvedCorner : ne),
                       bottomLeft: CGFloat(sw < 0 ? resolvedCorner : sw),
                       bottomRight: CGFloat(se < 0 ? resolvedCorner : se))
}

// Built once per frame refresh, so a radius can never describe a rect that has
// moved on. The top arc is shrunk by the title bar the rect already excludes: a
// circle that much smaller is internally tangent to the real one, so it can only
// pull clicks further inside the window.
struct Clamp {
    let rect: CGRect
    let frame: CGRect
    let zones: ResizeZones
    let dragBand: CGFloat
    let topRadius: CGFloat
    let bottomRadius: CGFloat
    init(rect: CGRect, titleBar: CGFloat, cornerRadius: CGFloat,
         frame: CGRect = .zero, zones: ResizeZones = .none, dragBand: CGFloat = 0) {
        // half the shorter side is the largest radius the two arc centres fit in
        let cap = min(rect.width, rect.height) / 2
        self.rect = rect
        self.frame = frame
        self.zones = zones
        self.dragBand = dragBand
        self.topRadius = min(max(0, cornerRadius - titleBar), cap)
        self.bottomRadius = min(cornerRadius, cap)
    }

    // The cursor keeps the full rect, corners included: edge panning toward a
    // corner needs both edges at once, which an arc holds the cursor off.
    func clamped(_ p: CGPoint) -> CGPoint {
        CGPoint(x: clamp(p.x, rect.minX, rect.maxX),
                y: clamp(p.y, rect.minY, rect.maxY))
    }

    // The rect corners lie outside the rounded window, where a click lands on
    // the app behind, which drops the game out of focus and releases the jail.
    // Presses project onto the arc instead.
    func rounded(_ q: CGPoint) -> CGPoint {
        let top = q.y < rect.midY
        let radius = top ? topRadius : bottomRadius
        guard radius > 0 else { return q }
        let left = q.x < rect.midX
        let cx = left ? rect.minX + radius : rect.maxX - radius
        let cy = top ? rect.minY + radius : rect.maxY - radius
        let dx = q.x - cx, dy = q.y - cy
        // only the quadrant beyond both arc centres is corner, anywhere else the
        // rect clamp already holds
        guard left == (dx < 0), top == (dy < 0) else { return q }
        let d = hypot(dx, dy)
        guard d > radius else { return q }
        // Whole points, matching the integer positions the tap produces.
        let s = radius / d
        return CGPoint(x: (cx + dx * s).rounded(), y: (cy + dy * s).rounded())
    }

    // Presses stay inside the rounded corners and leave all four corner squares
    // and edge bands to avoid resizing, while the cursor itself still reaches
    // the edge for edge panning.
    func clampedClick(_ p: CGPoint) -> CGPoint {
        let q = rounded(clamped(p))
        guard zones != .none else { return q }
        var r = q
        let nw = zones.topLeft
        if nw > 0, r.x < frame.minX + nw, r.y < frame.minY + nw {
            let x = frame.minX + nw
            let y = frame.minY + nw
            if x - r.x <= y - r.y { r.x = x } else { r.y = y }
        }
        let ne = zones.topRight
        if ne > 0, r.x >= frame.maxX - ne, r.y < frame.minY + ne {
            let x = frame.maxX - ne - 1
            let y = frame.minY + ne
            if r.x - x <= y - r.y { r.x = x } else { r.y = y }
        }
        let sw = zones.bottomLeft
        if sw > 0, r.x < frame.minX + sw, r.y >= frame.maxY - sw {
            let x = frame.minX + sw
            let y = frame.maxY - sw - 1
            if x - r.x <= r.y - y { r.x = x } else { r.y = y }
        }
        let se = zones.bottomRight
        if se > 0, r.x >= frame.maxX - se, r.y >= frame.maxY - se {
            let x = frame.maxX - se - 1
            let y = frame.maxY - se - 1
            if r.x - x <= r.y - y { r.x = x } else { r.y = y }
        }

        // Edge bands must not hide a corner exit beyond a small window's clamp.
        guard r.x >= rect.minX, r.x <= rect.maxX,
              r.y >= rect.minY, r.y <= rect.maxY else { return q }
        let b = zones.border
        if b > 0 {
            r.x = max(r.x, frame.minX + b)
            r.x = min(r.x, frame.maxX - b - 1)
            r.y = max(r.y, frame.minY + b)
            r.y = min(r.y, frame.maxY - b - 1)
        }

        // A small window may have no safe exit, so keep the cursor-clamped point.
        guard r.x >= rect.minX, r.x <= rect.maxX,
              r.y >= rect.minY, r.y <= rect.maxY else { return q }
        return r
    }

    func inDragBand(_ p: CGPoint) -> Bool {
        dragBand > 0 && p.y < frame.minY + dragBand
    }
}

// The game's three display modes, which decide what the jail does:
// - windowed: clicks follow the rounded corners, and the clamp excludes the title
//   bar unless the app draws its own.
// - borderless: a bare window at the game resolution (League centres it on the
//   display). No title bar and sharp corners, so the clamp is the plain rect;
//   a radius here would pull clicks off the minimap corner.
// - fullscreen: native fullscreen (the AX flag), where the game confines the
//   cursor itself and a second capture on top would fight its warps. The
//   jail releases.
enum WindowMode: Equatable {
    case windowed, borderless, fullscreen
}

// One on-screen window as the window server reports it, for the fallback
// below.
struct WindowListEntry: Equatable {
    let bounds: CGRect
    let layer: Int
}

// The window-server fallback's verdict: nothing usable, a display-sized
// window (release), or a frame with the mode the clamp should use.
enum FallbackWindow: Equatable {
    case none
    case fullscreen
    case window(mode: WindowMode, frame: CGRect)
}

// The size floor rejects chrome, tooltips and splash windows.
let minimumFallbackSide: CGFloat = 200

func fallbackWindow(entries: [WindowListEntry], displays: [CGRect]) -> FallbackWindow {
    var largest: WindowListEntry?
    var largestArea: CGFloat = 0
    for entry in entries where entry.bounds.width >= minimumFallbackSide
        && entry.bounds.height >= minimumFallbackSide {
        let area = entry.bounds.width * entry.bounds.height
        // The list is front to back, so an area tie keeps the earlier entry.
        guard area > largestArea else { continue }
        largest = entry
        largestArea = area
    }
    guard let largest = largest else { return .none }

    // A display-sized window cannot be told from native fullscreen without
    // Accessibility. Fighting the game's own cursor capture is worse, so release.
    if displays.contains(largest.bounds) { return .fullscreen }

    // Layer 0 has macOS chrome. League's borderless window sits at level 1000.
    return .window(mode: largest.layer == 0 ? .windowed : .borderless, frame: largest.bounds)
}

// The flag goes first because native fullscreen can keep the standard
// subrole. Exclusive fullscreen has no signal of its own and is a bare window
// at the display's size, indistinguishable from borderless at native
// resolution, so both get the plain rect clamp: a no-op on one display, and
// on two it keeps the cursor on the game's display.
func windowMode(standardWindow: Bool, hasCloseButton: Bool, fullScreen: Bool) -> WindowMode {
    if fullScreen { return .fullscreen }
    return standardWindow || hasCloseButton ? .windowed : .borderless
}

let inset: CGFloat = 1

// The clamp for a measured windowed or borderless frame (fullscreen never
// reaches here). Windowed carves out any native title bar and rounds the corners.
// Borderless has neither. nil once the inset leaves nothing: insetBy returns
// CGRect.null when a side is too thin, and null's infinite origin turns
// virtualPos into NaN permanently (NaN never compares equal, so every later
// re-clamp warps again).
func jailClamp(mode: WindowMode, frame: CGRect, closeButton: CGRect?,
               cornerRadius: CGFloat, zones: ResizeZones = .none,
               ownTitleBar: Bool = false) -> Clamp? {
    let windowed = mode == .windowed
    let bar = windowed ? inferredTitleBarHeight(closeButton: closeButton, frame: frame) : 0
    let titleBar = ownTitleBar ? 0 : bar
    let dragBand = ownTitleBar ? bar : 0
    var rect = frame
    rect.origin.y += titleBar
    rect.size.height -= titleBar
    let inner = rect.insetBy(dx: inset, dy: inset)
    guard !inner.isEmpty else { return nil }
    return Clamp(rect: inner, titleBar: titleBar, cornerRadius: windowed ? cornerRadius : 0,
                 frame: windowed ? frame : .zero, zones: windowed ? zones : .none,
                 dragBand: dragBand)
}

// A native title bar must be excluded from the clamp or click-flicks drag the
// window and ratchet the cursor out the top. Preferred measurement is the
// close button, which sits vertically centered in the title bar. No close
// button (nil) means hidden controls, where the ratio table takes over.
// jailClamp measures windowed mode only: borderless has no bar to find, and
// its game-size frame can land in the ratio band by accident.
func inferredTitleBarHeight(closeButton: CGRect?, frame: CGRect) -> CGFloat {
    if let btnRect = closeButton {
        let tb = btnRect.height + (btnRect.minY - frame.minY) * 2
        // a bar taller than its own window means a bad AX read, fall through
        if tb > 0 && tb < 80 && tb < frame.height { return tb }
    }
    for ratio in contentRatios {
        // 16..45 points spans the standard macOS title-bar heights
        let tb = frame.height - frame.width * ratio
        if tb >= 16 && tb <= 45 { return tb }
    }
    return 0
}
