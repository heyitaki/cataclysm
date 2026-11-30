// Jail engagement state and window measurement: the pure clamp geometry lives
// in JailMath.swift. AX failures keep its last rect once it has measured this
// engagement. Until then the window server supplies the bounds. This file owns
// both reads and the engaged/virtual-position bookkeeping for the tap callback.

import Cocoa

// Private SkyLight calls for a window's real corner radii (what JankyBorders
// uses). Resolved at runtime: before macOS 26 they do not exist, and a later
// release may drop them, so a missing symbol means the fallback radius.
private let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
private let slsMainConnectionID = skyLight.flatMap { dlsym($0, "SLSMainConnectionID") }
    .map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self) }
private let slsWindowQueryWindows = skyLight.flatMap { dlsym($0, "SLSWindowQueryWindows") }
    .map { unsafeBitCast($0, to: (@convention(c) (Int32, CFArray, UInt32) -> Unmanaged<CFTypeRef>?).self) }
private let slsWindowQueryResultCopyWindows = skyLight.flatMap { dlsym($0, "SLSWindowQueryResultCopyWindows") }
    .map { unsafeBitCast($0, to: (@convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?).self) }
private let slsWindowIteratorAdvance = skyLight.flatMap { dlsym($0, "SLSWindowIteratorAdvance") }
    .map { unsafeBitCast($0, to: (@convention(c) (CFTypeRef) -> Bool).self) }
private let slsWindowIteratorGetCornerRadii = skyLight.flatMap { dlsym($0, "SLSWindowIteratorGetCornerRadii") }
    .map { unsafeBitCast($0, to: (@convention(c) (CFTypeRef) -> Unmanaged<CFArray>?).self) }

// AX calls run on the thread that services the tap, and one refresh makes
// several. Unbounded calls into a stalled game would freeze the cursor via
// tap timeout.
let axTimeout: Float = 0.05
// Installed once, on first use. The timeout is per element (AXUIElement.h),
// and an element without its own uses the process-global one, so the
// system-wide set covers every window and button fetched later.
private let axTimeoutInstalled: Bool = {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axTimeout) == .success
}()
// The window's native-fullscreen state. Undocumented (the SDK only names the
// button, kAXFullScreenButtonAttribute) but what AppKit answers and window
// managers read.
let axFullScreenAttribute = "AXFullScreen"

enum ClampSource { case ax, windowList }

// Main-thread only: the tap source, timer, and notifications share the main
// run loop. Moving any of them off it would need synchronization here.
var clampArea: Clamp?
var clampSource: ClampSource?
// The game window's corner radius from the window server, with the frame it
// was measured at. nil until a read succeeds.
var measuredCornerRadius: (frame: CGRect, radius: CGFloat)?

var jailCornerRadius: CGFloat {
    windowedCornerRadius(measured: measuredCornerRadius?.radius,
                         macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
}
var virtualPos = CGPoint.zero
var engaged = false
// A left press withheld in the drag band: where it landed, and whether it
// is still a click (it has not moved past the slop).
var bandPress: (point: CGPoint, click: Bool)?

// The game's resize zones, read once per engagement rather than every tick.
var targetResizeZones = ResizeZones.none

// Engage and release transitions publish to the panel state so the menu bar
// icon can show the lock.
var onEngagedChange: ((Bool) -> Void)?
// Runtime gate for the whole jail feature: the panel toggle and the hotkey
// flip it and call refresh().
var jailEnabled = true
// A warp folds its displacement into the next mouse event's delta. Track it
// so integration sees only hand movement, otherwise our own warps feed back
// and the cursor rockets away.
var pendingWarp = CGPoint.zero
// refresh() held off engaging because the left button was down when it
// would have engaged (a title-bar drag that activated the game). Ends at the
// release: the tap's mouse-up hook refreshes so the cursor snaps into the
// game on release instead of at the next timer tick.
var engageDeferred = false

// One attribute read with the failure kinds the callers need apart: missing
// (.success(nil): the window has no such attribute, or answers it with the
// wrong type) is a fact about the window, failed says nothing about it.
struct AXFailure: Error {}
typealias AXRead<Value> = Result<Value?, AXFailure>

// notImplemented ("the process does not fully support the accessibility
// API") is permanent, so it counts as missing: as a failure it would keep the
// jail from ever engaging on such a process.
func axRead(_ el: AXUIElement, _ attribute: String) -> AXRead<CFTypeRef> {
    var ref: CFTypeRef?
    switch AXUIElementCopyAttributeValue(el, attribute as CFString, &ref) {
    case .success: return .success(ref)
    case .noValue, .attributeUnsupported, .notImplemented: return .success(nil)
    default: return .failure(AXFailure())
    }
}

// AppKit exposes a writable size only for resizable windows.
func axSettable(_ el: AXUIElement, _ attribute: String) -> AXRead<Bool> {
    var settable: DarwinBoolean = false
    switch AXUIElementIsAttributeSettable(el, attribute as CFString, &settable) {
    case .success: return .success(settable.boolValue)
    case .noValue, .attributeUnsupported, .notImplemented: return .success(nil)
    default: return .failure(AXFailure())
    }
}

func axElement(_ el: AXUIElement, _ attribute: String) -> AXRead<AXUIElement> {
    axRead(el, attribute).map { ref in
        ref.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
}

func axString(_ el: AXUIElement, _ attribute: String) -> AXRead<String> {
    axRead(el, attribute).map { $0 as? String }
}

// Any number counts (a non-AppKit AX server may answer 0/1), so this is
// looser than the settings reads, which reject numbers for bool keys.
func axBool(_ el: AXUIElement, _ attribute: String) -> AXRead<Bool> {
    axRead(el, attribute).map { ($0 as? NSNumber)?.boolValue }
}

func axPoint(_ ref: CFTypeRef) -> CGPoint? {
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue((ref as! AXValue), .cgPoint, &point) ? point : nil
}

func axSize(_ ref: CFTypeRef) -> CGSize? {
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue((ref as! AXValue), .cgSize, &size) ? size : nil
}

// A missing position stops short of the size read; a failed one is a failure.
func axRect(_ el: AXUIElement) -> AXRead<CGRect> {
    axRead(el, kAXPositionAttribute).flatMap { position in
        guard let origin = position.flatMap(axPoint) else { return .success(nil) }
        return axRead(el, kAXSizeAttribute).map { size in
            size.flatMap(axSize).map { CGRect(origin: origin, size: $0) }
        }
    }
}

// An app-domain read falls back to the global domain, the same lookup AppKit
// does for the game. The game reads these once at launch, so a change only
// matches after the game restarts.
func appResizeZones(_ bundle: String) -> ResizeZones {
    CFPreferencesAppSynchronize(bundle as CFString)
    func number(_ key: String) -> Double? {
        guard let n = CFPreferencesCopyAppValue(key as CFString, bundle as CFString) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    return resizeZones(border: number("AppleEdgeResizeBorderSize"),
                       corner: number("AppleEdgeResizeCornerSize"),
                       cornerNW: number("AppleEdgeResizeCornerSizeNW"),
                       cornerNE: number("AppleEdgeResizeCornerSizeNE"),
                       cornerSW: number("AppleEdgeResizeCornerSizeSW"),
                       cornerSE: number("AppleEdgeResizeCornerSizeSE"))
}

// One AX measurement of the game window. unreadable keeps the last AX rect,
// or tries the window server if AX has never measured this engagement.
// absent and fullscreen ask for release.
enum GameWindow {
    case absent, clamp(Clamp), fullscreen, unreadable
}

func gameWindow(_ app: NSRunningApplication) -> GameWindow {
    _ = axTimeoutInstalled
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    // Only a window that is missing (not one that timed out) falls back to
    // the main window: a stalled read says nothing about which is focused.
    guard case .success(var window) = axElement(ax, kAXFocusedWindowAttribute)
    else { return .unreadable }
    if window == nil {
        guard case .success(let mainEl) = axElement(ax, kAXMainWindowAttribute)
        else { return .unreadable }
        window = mainEl
    }
    guard let winEl = window else { return .absent }
    guard case .success(let minimized) = axBool(winEl, kAXMinimizedAttribute)
    else { return .unreadable }
    if minimized == true { return .absent }
    guard case .success(let rect?) = axRect(winEl) else { return .unreadable }
    // A chrome or fullscreen read that failed must not pass as absent: absent
    // chrome drops the title-bar exclusion, and an absent flag engages over
    // native fullscreen. A window without the attribute (or answering it with
    // another type) is missing, which is absent for real: borderless answers
    // AXUnknown for the subrole.
    guard case .success(let subrole) = axString(winEl, kAXSubroleAttribute),
          case .success(let fullScreen) = axBool(winEl, axFullScreenAttribute),
          case .success(let closeButton) = axElement(winEl, kAXCloseButtonAttribute)
    else { return .unreadable }
    let mode = windowMode(standardWindow: subrole == kAXStandardWindowSubrole,
                          hasCloseButton: closeButton != nil,
                          fullScreen: fullScreen ?? false)
    if mode == .fullscreen { return .fullscreen }

    // Fixed-size windows have no resize hit zones, even when they have chrome.
    var zones = ResizeZones.none
    var ownTitleBar = false
    if mode == .windowed {
        guard case .success(let resizable) = axSettable(winEl, kAXSizeAttribute)
        else { return .unreadable }
        if resizable == true { zones = targetResizeZones }

        // A native title bar always exposes its title text, even an empty one.
        // Apps that draw their own bar hide it. Content frames are no evidence:
        // Chromium shells report a zero frame for their content.
        guard case .success(let titleText) = axElement(winEl, kAXTitleUIElementAttribute)
        else { return .unreadable }
        ownTitleBar = titleText == nil

        // A new frame may be another window of the game, so measure again. A
        // miss (mid-move, where the two frame reads disagree) keeps the last
        // radius and retries next refresh.
        if measuredCornerRadius?.frame != rect,
           let radius = windowCornerRadius(pid: app.processIdentifier, frame: rect) {
            measuredCornerRadius = (rect, radius)
        }
    }

    // Only the title-bar measurement needs the button's rect, so it is read
    // after the fullscreen decision.
    var buttonRect: CGRect?
    if let closeButton {
        guard case .success(let measured) = axRect(closeButton) else { return .unreadable }
        buttonRect = measured
    }
    guard let clamp = jailClamp(mode: mode, frame: rect, closeButton: buttonRect,
                                cornerRadius: jailCornerRadius, zones: zones,
                                ownTitleBar: ownTitleBar) else { return .unreadable }
    return .clamp(clamp)
}

// The window list gives the window id for the AX frame (both are top-left
// global points). nil when the symbols are missing or the window is not
// listed yet, so the caller retries on the next refresh.
func windowCornerRadius(pid: pid_t, frame: CGRect) -> CGFloat? {
    guard let mainConnectionID = slsMainConnectionID,
          let queryWindows = slsWindowQueryWindows,
          let copyWindows = slsWindowQueryResultCopyWindows,
          let advance = slsWindowIteratorAdvance,
          let getCornerRadii = slsWindowIteratorGetCornerRadii,
          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return nil }
    for info in windows {
        guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
              ownerPID == pid,
              let bounds = info[kCGWindowBounds as String] as? [String: Any],
              CGRect(dictionaryRepresentation: bounds as CFDictionary) == frame,
              let windowID = info[kCGWindowNumber as String] as? NSNumber else { continue }
        guard let query = queryWindows(mainConnectionID(), [windowID] as CFArray, 0)?.takeRetainedValue(),
              let iterator = copyWindows(query)?.takeRetainedValue(),
              advance(iterator),
              // a new array on every call despite the Get name, so it is released
              let radii = getCornerRadii(iterator)?.takeRetainedValue() as? [NSNumber] else { return nil }
        return cornerRadius(fromRadii: radii.map { CGFloat($0.doubleValue) })
    }
    return nil
}

// The window server's answer for the game's window, used while AX has not
// measured: it never blocks on the game, so a stalled main thread cannot
// keep the jail from engaging. Alpha 0 windows are hidden surfaces.
func windowListWindow(_ app: NSRunningApplication) -> FallbackWindow {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] else { return .none }
    let entries = windows.compactMap { info -> WindowListEntry? in
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              pid == app.processIdentifier,
              (info[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
              let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              let layer = info[kCGWindowLayer as String] as? Int else { return nil }
        return WindowListEntry(bounds: frame, layer: layer)
    }
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else { return .none }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return .none }

    // The window list and CGDisplayBounds use the same top-left global
    // coordinates as the AX reads and CGWarpMouseCursorPosition, so nothing
    // converts; NSScreen frames are bottom-left and would not do.
    return fallbackWindow(entries: entries, displays: displays.prefix(Int(count)).map(CGDisplayBounds))
}

func cursorLocation() -> CGPoint {
    CGEvent(source: nil)?.location ?? .zero
}

func setEngaged(_ on: Bool) {
    if on == engaged { return }
    engaged = on
    if on {
        // Disassociate first so this warp folds into the next delta the same
        // way every later warp does and pendingWarp stays honest.
        CGAssociateMouseAndMouseCursorPosition(0)
        let loc = cursorLocation()
        // Whole points: the warp drops any fraction, which would leave the
        // drawn cursor off virtualPos for the whole engagement.
        let whole = CGPoint(x: loc.x.rounded(), y: loc.y.rounded())
        let target = clampArea.map { $0.clamped(whole) } ?? whole
        virtualPos = target
        pendingWarp = CGPoint(x: target.x - loc.x, y: target.y - loc.y)
        CGWarpMouseCursorPosition(virtualPos)
    } else {
        bandPress = nil
        pendingWarp = .zero
        CGAssociateMouseAndMouseCursorPosition(1)
    }
    // After the cursor work, so an observer reads a settled state.
    onEngagedChange?(on)
}

func releaseJail() {
    clampArea = nil
    clampSource = nil
    measuredCornerRadius = nil
    engageDeferred = false
    setEngaged(false)
}

// leftReleased: the caller saw the left button go up, so the session button
// state, which the window server updates after the tap has passed the event
// on, is not consulted for this refresh.
func refresh(leftReleased: Bool = false) {
    // tap != nil: engaging disassociates the hardware mouse from the cursor,
    // and only the tap callback moves it afterwards. With no tap (tapCreate
    // failed despite trust) that would freeze the cursor outright.
    guard jailEnabled, tap != nil,
          let front = NSWorkspace.shared.frontmostApplication,
          let bundle = front.bundleIdentifier,
          bundle == gameBundle else { return releaseJail() }
    if !engaged { targetResizeZones = appResizeZones(bundle) }
    switch gameWindow(front) {
    case .clamp(let c):
        clampArea = c
        clampSource = .ax
    case .unreadable:
        // Accessibility sees the close button, subrole and fullscreen flag, so
        // its measurement is better. Once it has measured, a transient failure
        // keeps its rect. The window server only stands in while Accessibility
        // has never answered for this engagement.
        if clampSource == .ax { break }
        switch windowListWindow(front) {
        case .fullscreen:
            return releaseJail()
        case .window(let mode, let frame):
            clampArea = jailClamp(mode: mode, frame: frame, closeButton: nil,
                                  cornerRadius: jailCornerRadius, zones: targetResizeZones)
            if clampArea != nil { clampSource = .windowList }
        case .none:
            break
        }
    case .absent, .fullscreen:
        return releaseJail()
    }
    guard let area = clampArea else { return }
    if !engaged {
        // Any press held at engagement defers until its release. A title-bar
        // press activating the game must not engage mid-drag, and neither the
        // cursor nor the press point says where it is: the window is moving
        // and its read lags behind. The session state also ends a deferral
        // whose release the tap missed (disabled by timeout across the mouse-up).
        engageDeferred = !leftReleased
            && CGEventSource.buttonState(.combinedSessionState, button: .left)
        // Skip the disassociate below: while not engaged it would freeze the
        // cursor mid-drag. The tap still needs reviving, for the mouse-up hook.
        if engageDeferred { return revive(tap) }
    }
    setEngaged(true)
    // Re-clamp after a window move or resize so the cursor and clicks cannot
    // sit outside the new rect until the next move event.
    let target = area.clamped(virtualPos)
    if target != virtualPos {
        // accumulate: the last tap event's warp may be unconsumed
        pendingWarp.x += target.x - virtualPos.x
        pendingWarp.y += target.y - virtualPos.y
        virtualPos = target
        CGWarpMouseCursorPosition(virtualPos)
    }
    // Self-heal: something may have re-associated the cursor (display change,
    // wake from sleep, another process) or disabled the tap. Both idempotent.
    CGAssociateMouseAndMouseCursorPosition(0)
    revive(tap)
}
