// Last-window quit rules, separate from Accessibility and AppKit so the
// decision can be tested without observing or quitting real applications.
// A standard window closing or an app hiding after a close-button press or
// Command-W starts a check. An unknown count keeps the app running.

import CoreGraphics
import Foundation

let lastWindowQuitDelay: TimeInterval = 0.3
let lastWindowManualCloseLimit: TimeInterval = 2
let lastWindowServerSettleTime: TimeInterval = 1
let lastWindowServerRetryInterval: TimeInterval = 0.1
let lastWindowButtonAreaSize: CGFloat = 60

struct ManualClose<Window: Equatable> {
    var pid: pid_t
    var window: Window?  // The pressed close button's window, nil for Command-W.
    var time: CFAbsoluteTime

    // Save-prompt replies can precede destruction, but a hide must follow
    // the close without other input.
    var laterInput = false
    var serverWindowCountAtClose: Int? = nil
}

func manualClose<Window>(_ close: ManualClose<Window>?, appliesTo pid: pid_t,
                         closedWindow: Window?, now: CFAbsoluteTime) -> Bool {
    guard let close, close.pid == pid,
          now - close.time < lastWindowManualCloseLimit else { return false }
    guard let closedWindow else { return !close.laterInput }
    if let window = close.window { return window == closedWindow }
    return true
}

func isInWindowButtonArea(_ point: CGPoint, windowBounds: CGRect) -> Bool {
    point.x >= windowBounds.minX && point.x < windowBounds.minX + lastWindowButtonAreaSize
        && point.y >= windowBounds.minY && point.y < windowBounds.minY + lastWindowButtonAreaSize
}

// Info.plist identifies menu bar apps even while they show a Dock icon,
// including those already regular when watching began.
func declaresMenuBarApp(_ info: [String: Any]?) -> Bool {
    ["LSUIElement", "LSBackgroundOnly"].contains { key in
        if let value = info?[key] as? NSNumber { return value.boolValue }
        if let value = info?[key] as? String {
            return ["1", "yes", "true"].contains(value.lowercased())
        }
        return false
    }
}

func isExemptFromLastWindowQuit(bundleID: String?, gameBundleID: String,
                                ownBundleID: String) -> Bool {
    guard let id = bundleID?.lowercased(), !id.isEmpty else { return true }
    return id == "com.apple.finder"
        || id == ownBundleID.lowercased()
        || id == gameBundleID.lowercased()
        || id.hasPrefix("com.riotgames.")
}

// yabai's test for a real window excludes hidden helpers and child windows.
func isServerWindowReal(tags: UInt64, attributes: UInt32, parentID: UInt32) -> Bool {
    parentID == 0
        && ((attributes & 0x2) != 0 || (tags & 0x400000000000000) != 0)
        && ((tags & 0x1) != 0 || ((tags & 0x2) != 0 && (tags & 0x80000000) != 0))
}

struct LastWindowFacts {
    var bundleID: String?
    var isAccessory: Bool
    var isTerminated: Bool
    var isHidden: Bool
    var closeHidApp: Bool
    var serverWindowCountAtClose: Int?
    var visibleWindowCount: Int?
    var trackedWindowCount: Int
    var serverWindowCount: Int?
    var wasEverAccessory: Bool
}

func shouldQuitAfterWindowClose(_ facts: LastWindowFacts, gameBundleID: String,
                               ownBundleID: String) -> Bool {
    guard !facts.isAccessory, !facts.isTerminated, !facts.wasEverAccessory,
          !isExemptFromLastWindowQuit(bundleID: facts.bundleID,
                                     gameBundleID: gameBundleID, ownBundleID: ownBundleID),
          facts.serverWindowCount == 0 else { return false }
    if facts.closeHidApp {
        return facts.isHidden
            && facts.serverWindowCountAtClose == 1
            && (facts.visibleWindowCount.map { $0 <= 1 } ?? false)
            && facts.trackedWindowCount <= 1
    }
    return facts.visibleWindowCount == 0 && facts.trackedWindowCount == 0
}
