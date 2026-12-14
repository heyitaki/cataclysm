// Last-window quit rules, separate from Accessibility and AppKit so the
// decision can be tested without observing or quitting real applications.
// A standard-window close in the frontmost app or one the user clicked can
// start a check. An unknown count keeps the app running.

import Foundation

let lastWindowQuitDelay: TimeInterval = 5
let lastWindowLaunchGrace: TimeInterval = 10
let lastWindowClickLimit: TimeInterval = 1

func closeCanTriggerQuit(closedWindowWasStandard: Bool, wasActiveAtClose: Bool,
                         secondsSinceClickOnApp: TimeInterval?) -> Bool {
    closedWindowWasStandard
        && (wasActiveAtClose || secondsSinceClickOnApp.map { $0 < lastWindowClickLimit } ?? false)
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
    var secondsSinceLaunchAtClose: TimeInterval
}

func shouldQuitAfterWindowClose(_ facts: LastWindowFacts, gameBundleID: String,
                               ownBundleID: String) -> Bool {
    facts.isRegular
        && !facts.isTerminated
        && !facts.wasEverAccessory
        && facts.secondsSinceLaunchAtClose >= lastWindowLaunchGrace
        && !isExemptFromLastWindowQuit(bundleID: facts.bundleID,
                                      gameBundleID: gameBundleID, ownBundleID: ownBundleID)
        && facts.visibleWindowCount == 0
        && facts.trackedWindowCount == 0
        && facts.serverWindowCount == 0
}
