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

// Raw CGEvent flag bits and HID usages keep these checks independent of the table.
let shift: UInt64 = 1 << 17
let control: UInt64 = 1 << 18
let option: UInt64 = 1 << 19
let command: UInt64 = 1 << 20
let ignored: UInt64 = (1 << 16) | (1 << 21) | (1 << 23) | 0xFFFF
let keyboard = "12815:20480"
let app = "com.blizzard.starcraft2"

func rule(_ trigger: KeyChord, _ output: KeyChord, scope: String? = nil,
          keyboardID: String = keyboard) -> KeyRule {
    KeyRule(keyboardID: keyboardID, scope: scope, trigger: trigger, output: output)
}

@main
struct KeyMapTests {
    static func main() {
        hidTests()
        combinationTests()
        heldCombinationTests()
        shapeTests()
        recorderTests()
        translationTests()
        codingTests()
        tableTests()
        reviewRegressionTests()
        finalReviewTests()
        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func hidTests() {
        let rules = [rule(KeyChord(key: 0xE2), KeyChord(key: 0xE3)),
                     rule(KeyChord(key: 0xE3), KeyChord(key: 0xE2)),
                     rule(KeyChord(key: 0xE6), KeyChord(key: 0xE0), scope: app),
                     rule(KeyChord(key: 0xE7), KeyChord(key: 0xE3), scope: app),
                     rule(KeyChord(key: 0x04), KeyChord(key: 0x05))]
        let map = Dictionary(uniqueKeysWithValues:
            resolveHIDMappings(rules, keyboardID: keyboard, bundleID: app))
        checkEq(map[0x7000000E2], 0x7000000E0, "app overrides left option")
        checkEq(map[0x7000000E6], 0x7000000E4, "modifier expands to right side")
        checkEq(map[0x7000000E3], 0x7000000E3, "left identity override survives")
        checkEq(map[0x7000000E7], 0x7000000E7, "right identity override survives")
        checkEq(map[0x700000004], 0x700000005, "unrelated Everywhere rule survives")
        checkEq(map.count, 5, "one entry per physical source")
        let everywhere = Dictionary(uniqueKeysWithValues:
            resolveHIDMappings(rules, keyboardID: keyboard, bundleID: "other"))
        checkEq(everywhere[0x7000000E2], 0x7000000E3, "other app uses Everywhere")
        check(resolveHIDMappings(rules, keyboardID: "1:2", bundleID: app).isEmpty,
              "HID rules isolate keyboard models")
        let crossEngine = rules + [rule(KeyChord(key: 0x04),
            KeyChord(modifiers: [.control], key: 0x16), scope: app)]
        check(!resolveHIDMappings(crossEngine, keyboardID: keyboard, bundleID: app)
            .contains { $0.src == 0x700000004 }, "combo override removes inherited HID trigger")
    }

    static func reviewRegressionTests() {
        let ctrlS = KeyChord(modifiers: [.control], key: 0x16)
        let cmdS = KeyChord(modifiers: [.command], key: 0x16)
        var state = KeyCombinationState()
        _ = state.step(keycode: 1, isDown: true, isRepeat: false, flags: control,
                       rules: [rule(ctrlS, cmdS)])
        check(state.step(keycode: 1, isDown: true, isRepeat: false, flags: 0,
                         rules: [rule(ctrlS, cmdS)]) == nil,
              "lost up: a new plain S down does not reuse Ctrl+S")
        check(state.isEmpty, "lost up: unmatched down clears the stale rule")

        let base: [UInt64: UInt64] = [0x7000000E2: 0x7000000E3,
                                     0x7000000E6: 0x7000000E7,
                                     0x700000039: 0x700000029]
        let override = rule(KeyChord(key: 0xE2), KeyChord(key: 0xE0), scope: app)
        let everywhere = Dictionary(uniqueKeysWithValues: resolveHIDMappings(
            [override], keyboardID: keyboard, bundleID: nil, base: base))
        checkEq(everywhere, base, "base: no current single-key rules keeps exactly the saved map")
        let scoped = Dictionary(uniqueKeysWithValues: resolveHIDMappings(
            [override], keyboardID: keyboard, bundleID: app, base: base))
        checkEq(scoped[0x7000000E2], 0x7000000E0, "base: covered left source overridden")
        checkEq(scoped[0x7000000E6], 0x7000000E4, "base: covered right source overridden")
        checkEq(scoped[0x700000039], 0x700000029, "base: uncovered source kept")
        let altS = KeyChord(modifiers: [.option], key: 0x16)
        checkEq(translateKeyTrigger(altS, rules: [], keyboardID: keyboard, scope: nil, base: base),
                cmdS, "base: recorded trigger uses saved modifier mapping")
        checkEq(translateKeyTrigger(altS, rules: [override], keyboardID: keyboard,
                                    scope: app, base: base), ctrlS,
                "base: recorded trigger uses Cataclysm override")
        checkEq(mappedKeycodes(base), Set([58, 61, 55, 54, 53]),
                "deferral includes source and destination keycodes")
        checkEq(mappedKeycodes([0x700000016: 0x70000003E]), Set([1, 96]),
                "deferral includes non-modifier mappings")

        let leftControl: UInt64 = 0x00000001
        let rightControl: UInt64 = 0x00002000
        let leftCommand: UInt64 = 0x00000008
        let rightCommand: UInt64 = 0x00000010
        let unrelated: UInt64 = (1 << 16) | (1 << 23) | 0x80 | option | 0x40
        checkEq(rewriteKeyFlags(command | leftCommand | rightCommand | unrelated,
                                trigger: cmdS, output: ctrlS),
                control | leftControl | unrelated,
                "flags clear both command sides and set left control")
        checkEq(rewriteKeyFlags(control | leftControl | rightControl | unrelated,
                                trigger: ctrlS, output: KeyChord(key: 0x3E)), unrelated,
                "flags clear both control sides for a plain output")

        check(KeyChord(modifiers: [.control, .shift]).recordingError?.contains("two or more") == true,
              "recorder rejects multiple modifiers at step one")
        check(KeyChord(modifiers: [.control], key: 0x39).recordingError?.contains("Caps Lock") == true,
              "recorder names Caps Lock plus modifier")
        check(KeyChord(modifiers: [.control]).recordingError == nil,
              "recorder accepts a lone modifier trigger")
        checkEq(rule(KeyChord(modifiers: [.control]), cmdS).recordingError,
                "A lone modifier cannot send a combination.", "recorder lone modifier message")
        checkEq(rule(ctrlS, KeyChord(modifiers: [.command])).recordingError,
                "A combination cannot send only modifiers.", "recorder modifier output message")

        let builtIn = RemapKeyboard(id: "0:1", name: "Built-in", connected: true)
        let bluetooth = RemapKeyboard(id: "76:2", name: "Magic Keyboard", connected: true)
        let usbApple = RemapKeyboard(id: "1452:3", name: "Apple", connected: true)
        let external = RemapKeyboard(id: keyboard, name: "RGB Keyboard", connected: true)
        let offline = RemapKeyboard(id: "4:5", name: "Offline", connected: false)
        check([builtIn, bluetooth, usbApple].allSatisfy(\.isApple), "all Apple vendor ids")
        check(!external.isApple, "non-Apple vendor stays physical")
        checkEq(defaultRemapKeyboardID([builtIn, bluetooth, external], rules: []), keyboard,
                "default prefers a connected non-Apple keyboard")
        let appleRule = rule(ctrlS, cmdS, keyboardID: bluetooth.id)
        checkEq(defaultRemapKeyboardID([builtIn, bluetooth, external], rules: [appleRule]),
                bluetooth.id, "default prefers a connected keyboard with rules")
        checkEq(defaultRemapKeyboardID([builtIn, offline],
                                       rules: [rule(ctrlS, cmdS, keyboardID: offline.id)]),
                builtIn.id, "offline rules do not take default priority")
        let named = KeyRule(keyboardID: keyboard, scope: nil, trigger: ctrlS, output: cmdS,
                            keyboardName: "RGB Keyboard")
        checkEq(decodeKeyRules(encodeKeyRules([named])).first?.keyboardName, "RGB Keyboard",
                "keyboard product name round trips in JSON")
        check(decodeKeyRules(encodeKeyRules([rule(ctrlS, cmdS)])).first?.keyboardName == nil,
              "old unnamed rules still decode")
    }

    static func finalReviewTests() {
        let swap: [UInt64: UInt64] = [0x7000000E2: 0x7000000E3,
                                     0x7000000E3: 0x7000000E2,
                                     0x7000000E6: 0x7000000E7,
                                     0x7000000E7: 0x7000000E6]
        checkEq(Dictionary(uniqueKeysWithValues: visibleSystemKeyMappings(swap)),
                [0x7000000E2: 0x7000000E3, 0x7000000E3: 0x7000000E2],
                "system rows collapse a mirrored Opt and Cmd swap to two rows")
        let rightOnly: [UInt64: UInt64] = [0x7000000E6: 0x7000000E7]
        checkEq(Dictionary(uniqueKeysWithValues: visibleSystemKeyMappings(rightOnly)), rightOnly,
                "system rows keep a right-side mapping without a left counterpart")
        let asymmetric: [UInt64: UInt64] = [0x7000000E2: 0x7000000E3, 0x7000000E6: 0x7000000E4]
        checkEq(Dictionary(uniqueKeysWithValues: visibleSystemKeyMappings(asymmetric)), asymmetric,
                "system rows keep an asymmetric right-side mapping")
        let regularKeys: [UInt64: UInt64] = [0x700000004: 0x700000005, 0x700000008: 0x700000009]
        checkEq(Dictionary(uniqueKeysWithValues: visibleSystemKeyMappings(regularKeys)), regularKeys,
                "system rows do not collapse regular usages four apart")
        checkEq(visibleSystemKeyMappings([0x7000000E0: 0x7000000E1,
                                         0x7000000E4: 0x7000000E5]).count, 1,
                "system rows collapse mirrored Ctrl and Shift mappings")
        checkEq(systemKeyLabels(0xFF00000003), ["Fn"], "system rows label the short Fn usage")
        checkEq(systemKeyLabels(0xFF0100000003), ["Fn"], "system rows label the extended Fn usage")
        checkEq(systemKeyLabels(0x7000000E2, physicalSource: true, appleKeyboard: false),
                ["⌥ Alt"], "system rows retain physical source labels")
        checkEq(systemKeyLabels(0x7000000E3), ["⌘ Cmd"], "system rows retain Mac output labels")
        checkEq(mappedKeycodes([0x700000039: 0x7000000E0]), Set([59]),
                "Caps Lock source does not defer on its lock state")
        checkEq(mappedKeycodes([0x700000016: 0x700000039]), Set([1]),
                "Caps Lock destination does not defer on its lock state")
    }

    static func combinationTests() {
        let ctrlS = KeyChord(modifiers: [.control], key: 0x16)
        let cmdS = KeyChord(modifiers: [.command], key: 0x16)
        let mapping = rule(ctrlS, cmdS)
        check(matchesKeyRule(mapping, keycode: 1, flags: control), "Ctrl+S matches")
        check(!matchesKeyRule(mapping, keycode: 1, flags: control | shift),
              "extra Shift does not match")
        check(!matchesKeyRule(mapping, keycode: 1, flags: 0), "S alone does not match")
        check(!matchesKeyRule(mapping, keycode: 59, flags: control), "Ctrl alone does not match")
        check(matchesKeyRule(mapping, keycode: 1, flags: control | ignored),
              "side bits, Caps Lock, Fn and keypad bits ignored")
        checkEq(rewriteKeyFlags(command | ignored, trigger: cmdS, output: ctrlS),
                control | (ignored & ~UInt64(0x18)) | 0x01, "Cmd+S to Ctrl+S rewrites only matching modifiers")
        checkEq(rewriteKeyFlags(control | option | ignored, trigger: ctrlS,
                                output: KeyChord(key: 0x3E)),
                option | (ignored & ~UInt64(0x2001)), "Ctrl+S to F5 preserves unrelated held flags")
        checkEq(rewriteKeyFlags(0, trigger: ctrlS, output: cmdS), command | 0x08,
                "release still sends output modifiers after trigger released")
        let scoped = rule(ctrlS, KeyChord(key: 0x3E), scope: app)
        let other = rule(KeyChord(modifiers: [.control], key: 0x04), cmdS)
        let rules = [mapping, other, scoped]
        checkEq(resolveCombinationRules(rules, keyboardID: keyboard, bundleID: app),
                [scoped, other], "app combo overrides exact trigger, keeps others")
        checkEq(resolveCombinationRules(rules, keyboardID: nil, bundleID: app),
                [scoped, other], "unknown sender allows every keyboard")
        check(resolveCombinationRules(rules, keyboardID: "1:2", bundleID: app).isEmpty,
              "known sender filters keyboard")
    }

    static func shapeTests() {
        let ctrl = KeyChord(modifiers: [.control])
        let s = KeyChord(key: 0x16)
        let ctrlS = KeyChord(modifiers: [.control], key: 0x16)
        checkEq(rule(ctrl, KeyChord(key: 0xE3)).shape, .singleKey, "modifier to modifier")
        checkEq(rule(ctrl, s).shape, .singleKey, "modifier to plain key")
        checkEq(rule(s, ctrl).shape, .singleKey, "plain key to modifier")
        checkEq(rule(s, ctrlS).shape, .combination, "plain key to combination")
        checkEq(rule(ctrlS, s).shape, .combination, "combination to plain key")
        checkEq(rule(ctrl, ctrlS).shape, .unsupported, "lone modifier to combo rejected")
        checkEq(rule(KeyChord(key: 0x39), ctrlS).shape, .unsupported,
                "Caps Lock to combo rejected")
        checkEq(rule(ctrlS, ctrl).shape, .unsupported, "combo to modifier rejected")
        checkEq(rule(ctrlS, KeyChord(key: 0x39)).shape, .unsupported,
                "combo to Caps Lock rejected")
        checkEq(rule(s, KeyChord(modifiers: [.control, .shift])).shape, .unsupported,
                "modifier-only output rejected")
        checkEq(rule(KeyChord(modifiers: [.control, .shift]), s).shape, .unsupported,
                "modifier-only combination trigger rejected")
        checkEq(rule(KeyChord(), s).shape, .unsupported, "empty chord rejected")
    }

    static func heldCombinationTests() {
        let mapping = rule(KeyChord(modifiers: [.command], key: 0x16),
                           KeyChord(modifiers: [.control], key: 0x16))
        var state = KeyCombinationState()
        checkEq(state.step(keycode: 1, isDown: true, isRepeat: false, flags: command,
                            rules: [mapping]), KeyRewrite(keycode: 1, flags: control | 0x01),
                "down remembers the fired rule")
        checkEq(state.step(keycode: 1, isDown: true, isRepeat: true, flags: 0, rules: []),
                KeyRewrite(keycode: 1, flags: control | 0x01),
                "repeat retains the rule after focus and modifiers change")
        checkEq(state.step(keycode: 1, isDown: false, isRepeat: false, flags: ignored, rules: []),
                KeyRewrite(keycode: 1, flags: control | (ignored & ~UInt64(0x18)) | 0x01), "up retains the original rule")
        check(state.isEmpty, "up clears the held rule")
        check(state.step(keycode: 1, isDown: true, isRepeat: true,
                         flags: command, rules: [mapping]) == nil,
              "repeat cannot start a new rule after a focus change")
        check(state.step(keycode: 1, isDown: false, isRepeat: false,
                         flags: command, rules: [mapping]) == nil,
              "unmatched release passes through")
    }

    static func recorderTests() {
        var recorder = KeyRecorder()
        check(recorder.step(keycode: 59, isDown: true, flags: control) == nil,
              "modifier down waits")
        checkEq(recorder.step(keycode: 1, isDown: true, flags: control),
                KeyChord(modifiers: [.control], key: 0x16), "records Ctrl+S on S down")
        check(recorder.step(keycode: 1, isDown: true, flags: control) == nil,
              "autorepeat does not complete twice")
        recorder = KeyRecorder()
        _ = recorder.step(keycode: 62, isDown: true, flags: control)
        checkEq(recorder.step(keycode: 62, isDown: false, flags: 0),
                KeyChord(modifiers: [.control]), "Ctrl alone completes on release")
        recorder = KeyRecorder()
        checkEq(recorder.step(keycode: 1, isDown: true, flags: 0),
                KeyChord(key: 0x16), "plain key completes on down")
        recorder = KeyRecorder()
        checkEq(recorder.step(keycode: 53, isDown: true, flags: 0),
                KeyChord(key: 0x29), "Esc is a key, not cancellation")
        recorder = KeyRecorder()
        _ = recorder.step(keycode: 59, isDown: true, flags: control)
        _ = recorder.step(keycode: 56, isDown: true, flags: control | shift)
        check(recorder.step(keycode: 59, isDown: false, flags: shift) == nil,
              "modifier-only chord waits for every release")
        checkEq(recorder.step(keycode: 56, isDown: false, flags: 0),
                KeyChord(modifiers: [.control, .shift]), "records all held modifiers")
        recorder = KeyRecorder()
        check(recorder.step(keycode: 63, isDown: true, flags: 1 << 23) == nil,
              "Fn is display-only")
    }

    static func translationTests() {
        let altS = KeyChord(modifiers: [.option], key: 0x16)
        let rules = [rule(KeyChord(key: 0xE2), KeyChord(key: 0xE3)),
                     rule(KeyChord(key: 0xE2), KeyChord(key: 0xE0), scope: app)]
        checkEq(translateKeyTrigger(altS, rules: rules, keyboardID: keyboard, scope: nil),
                KeyChord(modifiers: [.command], key: 0x16), "Alt to Cmd translates trigger")
        checkEq(translateKeyTrigger(altS, rules: rules, keyboardID: keyboard, scope: app),
                KeyChord(modifiers: [.control], key: 0x16), "translation uses selected scope")
        checkEq(translateKeyTrigger(KeyChord(key: 0xE2), rules: rules,
                                    keyboardID: keyboard, scope: nil),
                KeyChord(key: 0xE2), "single-key source stays physical")
        let impossible = [rule(KeyChord(key: 0xE2), KeyChord(key: 0x04))]
        check(translateKeyTrigger(altS, rules: impossible, keyboardID: keyboard,
                                  scope: nil) == nil, "non-modifier translation is rejected")
        let mappedKey = rules + [rule(KeyChord(key: 0x16), KeyChord(key: 0x3E))]
        checkEq(translateKeyTrigger(altS, rules: mappedKey, keyboardID: keyboard, scope: nil),
                KeyChord(modifiers: [.command], key: 0x3E),
                "combination key also follows the HID mapping")
        let modifierKey = [rule(KeyChord(key: 0x16), KeyChord(key: 0xE0))]
        check(translateKeyTrigger(altS, rules: modifierKey, keyboardID: keyboard,
                                  scope: nil) == nil, "translated modifier-only trigger is rejected")
    }

    static func codingTests() {
        let valid = rule(KeyChord(modifiers: [.control], key: 0x16), KeyChord(key: 0x3E))
        let encoded = encodeKeyRules([valid])
        checkEq(decodeKeyRules(encoded), [valid], "JSON round trip")
        check(decodeKeyRules("garbage").isEmpty, "garbage JSON falls back")
        check(decodeKeyRules("{}").isEmpty, "object is not a rule list")
        let object = try! JSONSerialization.jsonObject(with: Data(encoded.utf8)) as! [[String: Any]]
        var invalidUsage = object[0]
        invalidUsage["trigger"] = ["modifiers": [], "key": 999]
        var invalidID = object[0]
        invalidID["keyboardID"] = "12815:not-a-product"
        var invalidScope = object[0]
        invalidScope["scope"] = ""
        var invalidShape = object[0]
        invalidShape["output"] = ["modifiers": ["command"]]
        let mixed: [Any] = [object[0], invalidUsage, invalidID, invalidScope,
                            invalidShape, 42, ["missing": true]]
        let data = try! JSONSerialization.data(withJSONObject: mixed)
        checkEq(decodeKeyRules(String(decoding: data, as: UTF8.self)), [valid],
                "invalid entries dropped without discarding good entries")
    }

    static func tableTests() {
        checkEq(keyUsage(for: 1), 0x16, "S usage")
        checkEq(keyDefinition(0x3E)?.keycode, 96, "F5 keycode")
        checkEq(keyDefinition(0x6F)?.label, "F20", "F20 label")
        checkEq(keyDefinition(0x58)?.keycode, 76, "keypad enter")
        checkEq(keyDefinition(0x52)?.keycode, 126, "up arrow")
        checkEq(keyDefinition(0xE7)?.keycode, 54, "right command")
        checkEq(keyLabels(KeyChord(key: 0xE2), physicalSource: true, appleKeyboard: false),
                ["⌥ Alt"], "non-Apple single source says Alt")
        checkEq(keyLabels(KeyChord(key: 0xE3), physicalSource: true, appleKeyboard: false),
                ["Win"], "non-Apple single source says Win")
        checkEq(keyLabels(KeyChord(modifiers: [.command], key: 0x16),
                           physicalSource: true, appleKeyboard: false),
                ["⌘ Cmd", "S"], "combination always uses Mac names")
        checkEq(keyEventLabel(63), "Fn", "Fn display name")
    }
}
