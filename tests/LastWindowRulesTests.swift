// Harness for the quit-on-last-window rules (LastWindowRules.swift): which
// window closes and hides the user caused by hand, which clicks are worth checking for a
// close button, which apps are never quit, which bundles declare a menu bar
// app, and the final decision once the check has counted the app's remaining
// windows.
//
// Build and run: make test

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

let selfID = "io.github.heyitaki.cataclysm"
let gameID = "com.riotgames.LeagueofLegends.GameClient"

// Every condition for a quit holds; each test breaks exactly one.
let quittable = LastWindowFacts(
    bundleID: "com.apple.TextEdit",
    isAccessory: false,
    isTerminated: false,
    isHidden: false,
    closeHidApp: false,
    serverWindowCountAtClose: nil,
    visibleWindowCount: 0,
    trackedWindowCount: 0,
    serverWindowCount: 0,
    wasEverAccessory: false)

func decide(_ facts: LastWindowFacts, game: String = gameID) -> Bool {
    shouldQuitAfterWindowClose(facts, gameBundleID: game, ownBundleID: selfID)
}

func exempt(_ id: String?, game: String = gameID) -> Bool {
    isExemptFromLastWindowQuit(bundleID: id, gameBundleID: game, ownBundleID: selfID)
}

@main
struct LastWindowRulesTests {
    static func main() {
        triggerTests()
        buttonAreaTests()
        exemptionTests()
        menuBarBundleTests()
        decisionTests()
        serverWindowTests()
        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func triggerTests() {
        let app: pid_t = 10
        func press(_ window: Int, age: CFAbsoluteTime = 0.2, pid: pid_t = app) -> ManualClose<Int> {
            ManualClose(pid: pid, window: window, time: 100 - age)
        }
        func shortcut(age: CFAbsoluteTime = 0.05, pid: pid_t = app) -> ManualClose<Int> {
            ManualClose(pid: pid, window: nil, time: 100 - age)
        }
        func applies(_ close: ManualClose<Int>?, closed window: Int?, pid: pid_t = app) -> Bool {
            manualClose(close, appliesTo: pid, closedWindow: window, now: 100)
        }
        check(applies(press(7), closed: 7), "trigger: the user clicked this window's close button, even behind another app")
        check(!applies(press(7), closed: 8), "trigger: a close button press on another window of the app")
        check(applies(shortcut(), closed: 8), "trigger: Command-W in the frontmost app")
        check(!applies(shortcut(pid: 11), closed: 8), "trigger: Command-W went to another app")
        check(!applies(press(7, pid: 11), closed: 7), "trigger: a close button press in another app")
        check(!applies(nil, closed: 8),
              "trigger: an app closed its own window, such as a sign-in window giving way to the main one")
        check(!applies(press(7, age: lastWindowManualCloseLimit + 0.5), closed: 7),
              "trigger: an older close button press does not count")
        check(!applies(shortcut(age: lastWindowManualCloseLimit + 0.5), closed: 8),
              "trigger: an older Command-W does not count")
        check(applies(press(7), closed: nil), "trigger: the app hid itself when its close button was clicked")
        check(applies(shortcut(), closed: nil), "trigger: the app hid itself on Command-W")
        check(!applies(press(7, pid: 11), closed: nil), "trigger: an app hid after a close in another app")
        check(!applies(nil, closed: nil), "trigger: an app hid with no close, such as Command-H")

        var answered = press(7)
        answered.laterInput = true
        check(applies(answered, closed: 7),
              "trigger: the window closed after its save prompt was answered with a key or a click")
        var typed = shortcut()
        typed.laterInput = true
        check(applies(typed, closed: 8), "trigger: Command-W, then a key answering the save prompt")
        check(!applies(typed, closed: nil), "trigger: Command-W on a tab, then Command-H")
        check(!applies(answered, closed: nil),
              "trigger: a close button press, then Hide chosen from a menu")
    }

    // Close buttons measured in real windows sit within the first few dozen
    // points from the window's top-left corner, deeper under a tall toolbar.
    static func buttonAreaTests() {
        let window = CGRect(x: 100, y: 200, width: 800, height: 600)
        check(isInWindowButtonArea(CGPoint(x: 116, y: 216), windowBounds: window),
              "buttons: close button of a plain title bar")
        check(isInWindowButtonArea(CGPoint(x: 123, y: 225), windowBounds: window),
              "buttons: close button under a tall toolbar")
        check(!isInWindowButtonArea(CGPoint(x: 500, y: 216), windowBounds: window),
              "buttons: the middle of the title bar")
        check(!isInWindowButtonArea(CGPoint(x: 116, y: 600), windowBounds: window),
              "buttons: the window's content")
        check(!isInWindowButtonArea(CGPoint(x: 90, y: 216), windowBounds: window),
              "buttons: left of the window")
        check(!isInWindowButtonArea(CGPoint(x: 116, y: 190), windowBounds: window),
              "buttons: above the window")
    }

    static func exemptionTests() {
        check(!exempt("com.apple.TextEdit"), "exempt: an ordinary app is not exempt")
        check(exempt(nil), "exempt: no bundle id")
        check(exempt(""), "exempt: empty bundle id")
        check(exempt("com.apple.finder"), "exempt: Finder")
        check(exempt("com.apple.Finder"), "exempt: Finder, any case")
        check(exempt(selfID), "exempt: Cataclysm itself")
        check(exempt(gameID), "exempt: the chosen game")
        check(exempt("COM.RIOTGAMES.LEAGUEOFLEGENDS.GAMECLIENT"), "exempt: the chosen game, any case")
        check(exempt("com.example.Game", game: "com.example.Game"), "exempt: a non-Riot chosen game")
        check(!exempt("com.example.Game", game: "(none)"), "exempt: no target chosen exempts nothing extra")
        check(exempt("com.riotgames.RiotGames.RiotClient"), "exempt: Riot Client")
        check(exempt("com.riotgames.LeagueofLegends.LeagueClientUx"), "exempt: League launcher")
        check(exempt("Com.RiotGames.Anything"), "exempt: any Riot app, any case")
        check(!exempt("com.example.riotgames"), "exempt: riotgames only counts as the vendor prefix")
        check(!exempt("com.riotgamesfan.app"), "exempt: prefix match stops at the dot")
    }

    static func menuBarBundleTests() {
        check(!declaresMenuBarApp(nil), "bundle: no Info.plist")
        check(!declaresMenuBarApp([:]), "bundle: an ordinary app")
        check(declaresMenuBarApp(["LSUIElement": true]), "bundle: LSUIElement true")
        check(declaresMenuBarApp(["LSUIElement": NSNumber(value: 1)]), "bundle: LSUIElement as the number 1")
        check(declaresMenuBarApp(["LSUIElement": "1"]), "bundle: LSUIElement as the string 1")
        check(declaresMenuBarApp(["LSUIElement": "YES"]), "bundle: LSUIElement as the string YES")
        check(!declaresMenuBarApp(["LSUIElement": false]), "bundle: LSUIElement false")
        check(!declaresMenuBarApp(["LSUIElement": "0"]), "bundle: LSUIElement as the string 0")
        check(declaresMenuBarApp(["LSBackgroundOnly": true]), "bundle: LSBackgroundOnly true")
    }

    static func decisionTests() {
        check(decide(quittable), "decide: every condition holds")

        var f = quittable
        f.isAccessory = true
        check(!decide(f), "decide: menu bar app")

        f = quittable
        f.isHidden = true
        check(decide(f), "decide: an app that went background-only after its last window closed")

        f = quittable
        f.isHidden = true
        f.visibleWindowCount = 1
        check(!decide(f), "decide: an app that hid itself with another window still open")

        f = quittable
        f.isTerminated = true
        check(!decide(f), "decide: already quit")

        f = quittable
        f.visibleWindowCount = 1
        check(!decide(f), "decide: a window remains, minimized ones included")

        f = quittable
        f.visibleWindowCount = nil
        check(!decide(f), "decide: the window read failed, so the count is unknown")

        f = quittable
        f.trackedWindowCount = 1
        check(!decide(f), "decide: a window remains on another Space")

        f = quittable
        f.serverWindowCount = 1
        check(!decide(f), "decide: the window server still shows a window, such as one on another Space")

        f = quittable
        f.serverWindowCount = nil
        check(!decide(f), "decide: no window server answer keeps the app running")

        f = quittable
        f.wasEverAccessory = true
        check(!decide(f), "decide: a menu bar app showing a Dock icon while its settings are open")

        f = quittable
        f.bundleID = "com.apple.finder"
        check(!decide(f), "decide: exempt app")

        // The close hid the app, so the closed window is still listed.
        let hidden = LastWindowFacts(
            bundleID: "com.hnc.Discord",
            isAccessory: false,
            isTerminated: false,
            isHidden: true,
            closeHidApp: true,
            serverWindowCountAtClose: 1,
            visibleWindowCount: 1,
            trackedWindowCount: 1,
            serverWindowCount: 0,
            wasEverAccessory: false)
        check(decide(hidden), "decide: the app hid its only window instead of closing it")

        f = hidden
        f.serverWindowCountAtClose = 2
        check(!decide(f), "decide: the app hid with a window open on a Space Cataclysm never saw")

        f = hidden
        f.serverWindowCountAtClose = nil
        check(!decide(f), "decide: the window count at the close is unknown")

        f = hidden
        f.visibleWindowCount = 0
        f.trackedWindowCount = 0
        check(decide(f), "decide: the app hid itself and its window is no longer listed")

        f = hidden
        f.isHidden = false
        check(!decide(f), "decide: the app was shown again before the check")

        f = hidden
        f.visibleWindowCount = 2
        f.trackedWindowCount = 2
        check(!decide(f), "decide: the app hid itself with a second window open")

        f = hidden
        f.visibleWindowCount = nil
        check(!decide(f), "decide: the hidden app's window read failed")

        f = hidden
        f.trackedWindowCount = 2
        check(!decide(f), "decide: the hidden app has a window on another Space")

        f = hidden
        f.serverWindowCount = 1
        check(!decide(f), "decide: the window server still shows a window of the hidden app")

        f = quittable
        f.bundleID = "com.example.Game"
        check(!decide(f, game: "com.example.Game"), "decide: the chosen game")
    }

    // Tag and attribute values read from real windows with SkyLight.
    static func serverWindowTests() {
        check(isServerWindowReal(tags: 0x300000100482001, attributes: 0x3, parentID: 0),
              "server: an open document window")
        check(isServerWindowReal(tags: 0x300000100082401, attributes: 0x3, parentID: 0),
              "server: an open browser window")
        check(!isServerWindowReal(tags: 0x300000100480001, attributes: 0x1, parentID: 0),
              "server: a closed window the app kept in memory")
        check(!isServerWindowReal(tags: 0x1400c0402, attributes: 0x1, parentID: 0),
              "server: a hidden helper window")
        check(!isServerWindowReal(tags: 0x300000100482001, attributes: 0x3, parentID: 6048),
              "server: a child window")
        check(isServerWindowReal(tags: 0x400000000000001, attributes: 0x1, parentID: 0),
              "server: a minimized window")
    }
}
