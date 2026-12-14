// Last-window quit rules, separate from Accessibility and AppKit so the
// decision can be tested without observing or quitting real applications.
// Only a standard window closed with its close button or Command-W in the
// frontmost app starts a check. An unknown count keeps the app running.

import CoreGraphics
import Foundation

let lastWindowQuitDelay: TimeInterval = 0.3
let lastWindowManualCloseLimit: TimeInterval = 2
let lastWindowServerSettleTime: TimeInterval = 1
let lastWindowServerRetryInterval: TimeInterval = 0.1
let lastWindowButtonAreaSize: CGFloat = 60

func closeCanTriggerQuit(closedWindowWasStandard: Bool, wasActiveAtClose: Bool,
                         secondsSinceCloseButtonPress: TimeInterval?,
                         secondsSinceCloseShortcut: TimeInterval?) -> Bool {
    closedWindowWasStandard
        && ((secondsSinceCloseButtonPress.map { $0 < lastWindowManualCloseLimit } ?? false)
            || (wasActiveAtClose
                && (secondsSinceCloseShortcut.map { $0 < lastWindowManualCloseLimit } ?? false)))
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
    var isRegular: Bool
    var isTerminated: Bool
    var visibleWindowCount: Int?
    var trackedWindowCount: Int
    var serverWindowCount: Int?
    var wasEverAccessory: Bool
}

func shouldQuitAfterWindowClose(_ facts: LastWindowFacts, gameBundleID: String,
                               ownBundleID: String) -> Bool {
    facts.isRegular
        && !facts.isTerminated
        && !facts.wasEverAccessory
        && !isExemptFromLastWindowQuit(bundleID: facts.bundleID,
                                      gameBundleID: gameBundleID, ownBundleID: ownBundleID)
        && facts.visibleWindowCount == 0
        && facts.trackedWindowCount == 0
        && facts.serverWindowCount == 0
}
