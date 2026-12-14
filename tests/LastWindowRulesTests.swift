// Harness for the quit-on-last-window rules (LastWindowRules.swift): which
// window closes the user made by hand, which clicks are worth checking for a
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
    isRegular: true,
    isTerminated: false,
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
        func trigger(standard: Bool = true, active: Bool = false,
                     press: TimeInterval? = nil, shortcut: TimeInterval? = nil) -> Bool {
            closeCanTriggerQuit(closedWindowWasStandard: standard, wasActiveAtClose: active,
                                secondsSinceCloseButtonPress: press,
                                secondsSinceCloseShortcut: shortcut)
        }
        check(trigger(press: 0.2), "trigger: the user clicked this window's close button, even behind another app")
        check(trigger(active: true, shortcut: 0.05), "trigger: Command-W in the frontmost app")
        check(!trigger(shortcut: 0.05), "trigger: Command-W went to another app")
        check(!trigger(active: true),
              "trigger: the frontmost app closed its own window, such as a sign-in window giving way to the main one")
        check(!trigger(), "trigger: a background app closed its own window")
        check(!trigger(press: lastWindowManualCloseLimit + 0.5), "trigger: an older close button press does not count")
        check(!trigger(active: true, shortcut: lastWindowManualCloseLimit + 0.5),
              "trigger: an older Command-W does not count")
        check(!trigger(standard: false, press: 0.2), "trigger: closing a palette or dialog never starts a check")
        check(!trigger(standard: false, active: true, shortcut: 0.05),
              "trigger: Command-W on a palette or dialog never starts a check")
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
        f.isRegular = false
        check(!decide(f), "decide: menu bar or background app")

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
