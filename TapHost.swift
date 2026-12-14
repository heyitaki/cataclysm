// Event-tap creation and lifecycle: the HID head-insert tap whose callback
// rewrites locations and deltas so the game only ever sees in-bounds,
// self-consistent events, and the scroll filter's own tail-append tap.

import Cocoa

var tap: CFMachPort?

let mask: CGEventMask =
    (1 << CGEventType.mouseMoved.rawValue) |
    (1 << CGEventType.leftMouseDragged.rawValue) |
    (1 << CGEventType.rightMouseDragged.rawValue) |
    (1 << CGEventType.otherMouseDragged.rawValue) |
    (1 << CGEventType.leftMouseDown.rawValue) |
    (1 << CGEventType.leftMouseUp.rawValue) |
    (1 << CGEventType.rightMouseDown.rawValue) |
    (1 << CGEventType.rightMouseUp.rawValue) |
    (1 << CGEventType.otherMouseDown.rawValue) |
    (1 << CGEventType.otherMouseUp.rawValue)

let callback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    // The release that ends a deferred title-bar drag. After this callback
    // returns, so the AX reads do not hold this event past the tap timeout;
    // the event is the proof of the release, so refresh does not re-read the
    // button state.
    if type == .leftMouseUp, engageDeferred {
        DispatchQueue.main.async { refresh(leftReleased: true) }
    }
    // A replayed band click is posted at the cursor and only relocated here:
    // posting at the click point would move the cursor there.
    if event.getIntegerValueField(.eventSourceUserData) == bandClickTag {
        event.location = bandClickPoint
        return Unmanaged.passUnretained(event)
    }
    guard engaged, let area = clampArea else { return Unmanaged.passUnretained(event) }
    // Clicks can re-associate the cursor, and the hand then drags the real
    // cursor until the next refresh heals it. Reasserting on every event costs
    // about as much as the warp below.
    CGAssociateMouseAndMouseCursorPosition(0)
    let rawLocation = event.location
    let raw = CGPoint(x: event.getDoubleValueField(.mouseEventDeltaX),
                      y: event.getDoubleValueField(.mouseEventDeltaY))
    let motion = handMotion(raw: raw, location: rawLocation, previous: lastRawLocation,
                            button: buttonTypes.contains(type))
    lastRawLocation = rawLocation
    let old = virtualPos
    virtualPos = area.clamped(CGPoint(x: old.x + motion.x, y: old.y + motion.y))
    let applied = CGPoint(x: virtualPos.x - old.x, y: virtualPos.y - old.y)
    // Warp every event: a stray re-association is undetectable, since a cursor
    // position read still returns what we last wrote, and at a corner both axes
    // pin, so a change-gated warp would never fire where the cursor leaks.
    // A press or release that moved nothing skips it: the cursor is already
    // where the last move drew it.
    if applied != .zero || !buttonTypes.contains(type) {
        CGWarpMouseCursorPosition(virtualPos)
    }

    // A press in a hidden native bar would arm a window drag (and a
    // double-click would run the system action), so it is withheld. To
    // everything downstream the button stays up: drags arrive as plain moves,
    // the release is dropped, and an unmoved press is replayed as one click.
    var kind = type
    if kind == .leftMouseDown { bandPress = nil }
    if kind == .leftMouseDragged, let press = bandPress {
        // Compared in click coordinates: the stored point is shifted off the
        // resize zones, so the raw cursor in a corner already sits past the slop.
        if press.click {
            let at = area.clampedClick(virtualPos)
            if hypot(at.x - press.point.x, at.y - press.point.y) > bandClickSlop {
                bandPress = (press.point, false)
            }
        }
        event.type = .mouseMoved
        kind = .mouseMoved
    }

    // Presses and drags land inside the rounded corners and off the resize
    // zones. The cursor itself stays at virtualPos, so mouseMoved keeps the
    // full reach.
    let location = kind == .mouseMoved ? virtualPos : area.clampedClick(virtualPos)
    if kind == .leftMouseDown, area.inDragBand(virtualPos) {
        bandPress = (location, true)
        return nil
    }
    if kind == .leftMouseUp, let press = bandPress {
        bandPress = nil
        if press.click { DispatchQueue.main.async { postBandClick(at: press.point) } }
        return nil
    }
    event.location = location
    // A pinned location with a large raw delta would keep delta-reading
    // consumers moving through the clamp.
    event.setDoubleValueField(.mouseEventDeltaX, value: Double(applied.x))
    event.setDoubleValueField(.mouseEventDeltaY, value: Double(applied.y))
    return Unmanaged.passUnretained(event)
}

let buttonTypes: Set<CGEventType> = [.leftMouseDown, .leftMouseUp, .rightMouseDown,
                                     .rightMouseUp, .otherMouseDown, .otherMouseUp]

// Tags the replayed click so the tap passes it through untouched.
let bandClickTag: Int64 = 0x63_6c_61_6d

// Further than this and a withheld press was a drag, not a click.
let bandClickSlop: CGFloat = 4

// Where the tap relocates the replayed click.
var bandClickPoint = CGPoint.zero

func postBandClick(at p: CGPoint) {
    bandClickPoint = p
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type,
                              mouseCursorPosition: cursorLocation(), mouseButton: .left) else { return }
        e.setIntegerValueField(.eventSourceUserData, value: bandClickTag)
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        e.post(tap: .cghidEventTap)
    }
}

// Returns whether the tap came up. False is never fatal: the app keeps
// running and shows the feature as unavailable (a lost or missing
// Accessibility grant is the common cause and is recoverable).
func startTap() -> Bool {
    tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                            options: .defaultTap, eventsOfInterest: mask,
                            callback: callback, userInfo: nil)
    guard let tapPort = tap else { return false }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tapPort, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tapPort, enable: true)
    return true
}

// Invalidating the mach port also invalidates its run loop source, so the
// callback can never fire again on a revoked grant.
func stopTap() {
    if let t = tap {
        CGEvent.tapEnable(tap: t, enable: false)
        CFMachPortInvalidate(t)
    }
    tap = nil
}

// Scroll filter tap. Its own tail-append tap on scrollWheel only, so it sees
// whatever vendor drivers produced and gets the last word.
// Never add the scrollWheel bit to the jail's head-insert mask: the masks are
// disjoint on purpose, so no event ever runs through both callbacks and a
// wheel notch can never reach the jail's warp path.

var scrollTap: CFMachPort?
// One long-lived value: residue and the burst timer must survive across
// events; a fresh instance per event silently breaks sub-1.0 multipliers.
var scrollState = ScrollFilterState()

// decideScrollEvent's time parameter is SECONDS; CGEvent.timestamp is mach
// ticks (~41.7ns). Read the timebase once at startup (lazy global). Passing
// ticks raw makes every event look like a burst boundary, so residue resets
// each time and sub-1.0 multipliers emit nothing.
let machTicksToSeconds: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1_000_000_000
}()

let scrollMask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue

let scrollCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = scrollTap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard type == .scrollWheel else { return Unmanaged.passUnretained(event) }

    // Capture originals before any setter runs: the line-delta setter
    // synthesizes the point and fixed-point fields, so a read after a write
    // returns what the write derived, not what the hardware sent.
    let vertical = AxisDeltas(
        line: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
        point: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
        fixedPt: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1))
    let horizontal = AxisDeltas(
        line: event.getIntegerValueField(.scrollWheelEventDeltaAxis2),
        point: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
        fixedPt: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2))
    let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
    let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
    let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
    let time = Double(event.timestamp) * machTicksToSeconds

    let decision = decideScrollEvent(
        vertical: vertical,
        horizontal: horizontal,
        isContinuous: isContinuous,
        scrollPhase: scrollPhase,
        momentumPhase: momentumPhase,
        verticalConfig: scrollVerticalConfig,
        horizontalConfig: scrollHorizontalConfig,
        time: time,
        state: &scrollState)

    if scrollDump {
        print("scroll t=\(String(format: "%.4f", time))"
            + " cont=\(isContinuous ? 1 : 0) phase=\(scrollPhase)"
            + " momentum=\(momentumPhase)"
            + " v[\(axisDescription(vertical))] h[\(axisDescription(horizontal))]"
            + " -> \(decisionDescription(decision))")
    }

    switch decision {
    case .passUnchanged:
        return Unmanaged.passUnretained(event)
    case .swallow:
        // Returning nil from the callback is the swallow.
        return nil
    case .rewrite(let v, let h):
        // A nil axis carried nothing: leave its fields untouched. flatten
        // must come from the same per-axis config that produced the deltas.
        if let v = v {
            applyAxisDeltas(v, to: event, axis: .vertical,
                            flatten: scrollVerticalConfig.flatten)
        }
        if let h = h {
            applyAxisDeltas(h, to: event, axis: .horizontal,
                            flatten: scrollHorizontalConfig.flatten)
        }
        return Unmanaged.passUnretained(event)
    }
}

private func axisDescription(_ d: AxisDeltas) -> String {
    "line=\(d.line) point=\(d.point) fixed=\(d.fixedPt)"
}

private func decisionDescription(_ decision: ScrollDecision) -> String {
    switch decision {
    case .passUnchanged:
        return "pass"
    case .swallow:
        return "swallow"
    case .rewrite(let v, let h):
        let vs = v.map(axisDescription) ?? "untouched"
        let hs = h.map(axisDescription) ?? "untouched"
        return "rewrite v[\(vs)] h[\(hs)]"
    }
}

func startScrollTap() -> Bool {
    scrollTap = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap,
                                  options: .defaultTap, eventsOfInterest: scrollMask,
                                  callback: scrollCallback, userInfo: nil)
    guard let tapPort = scrollTap else { return false }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tapPort, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tapPort, enable: true)
    return true
}

func stopScrollTap() {
    if let t = scrollTap {
        CGEvent.tapEnable(tap: t, enable: false)
        CFMachPortInvalidate(t)
    }
    scrollTap = nil
}

var keyTap: CFMachPort?
var keyDump = false
var keyFrontmostBundleID: String?
var keyRules: [KeyRule] = []
var keyCapture: KeyCapture?
var keyCombinationState = KeyCombinationState()

let keyMask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
    | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)

func senderKeyboardID(_ event: CGEvent) -> String? {
    // ponytail: sender is unknown, use the dump-keys probe with two keyboards before filtering by device.
    nil
}

// Keep capture alive through releases so neither step leaks an orphan key-up.
final class KeyCapture {
    var onChord: ((KeyChord) -> Void)?
    var onDrain: (() -> Void)?
    var onUnsupported: ((String) -> Void)?
    private(set) var stopping = false
    private var down = Set<Int>()
    private var flags: UInt64 = 0
    private var recorder = KeyRecorder()
    private var waitingForRelease = false

    func cancel() {
        stopping = true
        onDrain?()
    }

    func consume(keycode: Int, type: CGEventType, flags: UInt64) {
        self.flags = flags
        if type == .keyDown { down.insert(keycode) }
        if type == .keyUp { down.remove(keycode) }
        if !stopping, !waitingForRelease {
            if keyUsage(for: keycode) == nil {
                onUnsupported?("\(keyEventLabel(keycode)) cannot be remapped.")
            } else if let chord = recorder.step(keycode: keycode, isDown: type != .keyUp,
                                                flags: flags) {
                waitingForRelease = true
                onChord?(chord)
            }
        }
        drain()
    }

    func stop() {
        stopping = true
        down = down.filter { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) }
        drain()
    }

    private func drain() {
        guard down.isEmpty, flags & KeyModifier.flagMask == 0 else { return }
        if stopping {
            onDrain?()
        } else if waitingForRelease {
            waitingForRelease = false
            recorder = KeyRecorder()
        }
    }
}

let keyCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        keyCombinationState = KeyCombinationState()
        keyCapture?.cancel()
        revive(keyTap)
        return Unmanaged.passUnretained(event)
    }
    let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags.rawValue
    if keyDump {
        let fields = (0...255).compactMap { index -> String? in
            guard let field = CGEventField(rawValue: UInt32(index)) else { return nil }
            let value = event.getIntegerValueField(field)
            return value == 0 ? nil : "\(index)=\(value)"
        }
        print("key type=\(type.rawValue) keycode=\(code) flags=\(flags) " + fields.joined(separator: " "))
    }
    if let capture = keyCapture {
        capture.consume(keycode: code, type: type, flags: flags)
        return nil
    }
    guard type == .keyDown || type == .keyUp else { return Unmanaged.passUnretained(event) }
    let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let rules = type == .keyDown && !isRepeat
        ? resolveCombinationRules(keyRules, keyboardID: senderKeyboardID(event),
                                  bundleID: keyFrontmostBundleID) : []
    if let output = keyCombinationState.step(keycode: code, isDown: type == .keyDown,
                                             isRepeat: isRepeat, flags: flags, rules: rules) {
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(output.keycode))
        event.flags = CGEventFlags(rawValue: output.flags)
    }

    // Observe the delivered shortcut so remapped keys count as the app sees them.
    // Other keys rule out a hide, but may answer a close's save prompt.
    let wKeycode: Int64 = 13
    if type == .keyDown, !isRepeat {
        noteKeyDown(closesWindow: event.getIntegerValueField(.keyboardEventKeycode) == wKeycode
            && event.flags.contains(.maskCommand))
    }
    return Unmanaged.passUnretained(event)
}

func startKeyTap() -> Bool {
    keyTap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                              options: .defaultTap, eventsOfInterest: keyMask,
                              callback: keyCallback, userInfo: nil)
    guard let port = keyTap else { return false }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    return true
}

func stopKeyTap() {
    if let port = keyTap {
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
    }
    keyTap = nil
    keyCapture = nil
    keyCombinationState = KeyCombinationState()
}

// Self-heal, run by refresh() whenever it engages or defers: macOS disables
// taps under load or on wake, and the disabled-type callback only runs if
// events still reach it. No-op while the tap was never started.
func revive(_ port: CFMachPort?) {
    if let t = port, !CGEvent.tapIsEnabled(tap: t) {
        CGEvent.tapEnable(tap: t, enable: true)
    }
}
