// Pure keyboard rules shared by the HID engine, event tap, recorder and panel.
import Foundation

enum KeyModifier: String, CaseIterable, Codable {
    case control, option, shift, command

    var flag: UInt64 {
        switch self {
        case .shift: return 1 << 17
        case .control: return 1 << 18
        case .option: return 1 << 19
        case .command: return 1 << 20
        }
    }

    var usage: UInt32 {
        switch self {
        case .control: return 0xE0
        case .shift: return 0xE1
        case .option: return 0xE2
        case .command: return 0xE3
        }
    }

    // NX device masks from IOLLEvent.h, independent of the side-agnostic flags.
    var leftDeviceFlag: UInt64 {
        switch self {
        case .control: return 0x00000001
        case .shift: return 0x00000002
        case .option: return 0x00000020
        case .command: return 0x00000008
        }
    }

    var deviceFlags: UInt64 {
        switch self {
        case .control: return leftDeviceFlag | 0x00002000
        case .shift: return leftDeviceFlag | 0x00000004
        case .option: return leftDeviceFlag | 0x00000040
        case .command: return leftDeviceFlag | 0x00000010
        }
    }

    static let flagMask: UInt64 = allCases.reduce(0) { $0 | $1.flag }

    static func from(usage: UInt32) -> KeyModifier? {
        allCases.first { $0.usage == usage || $0.usage + 4 == usage }
    }

    static func from(flags: UInt64) -> Set<KeyModifier> {
        Set(allCases.filter { flags & $0.flag != 0 })
    }
}

struct KeyChord: Codable, Hashable {
    let modifiers: Set<KeyModifier>
    let key: UInt32?

    init(modifiers: Set<KeyModifier> = [], key: UInt32? = nil) {
        if let key, let modifier = KeyModifier.from(usage: key) {
            self.modifiers = modifiers.union([modifier])
            self.key = nil
        } else {
            self.modifiers = modifiers
            self.key = key
        }
    }

    var flags: UInt64 { modifiers.reduce(0) { $0 | $1.flag } }
    var isValid: Bool {
        if let key {
            return keyDefinition(key) != nil && KeyModifier.from(usage: key) == nil
        }
        return !modifiers.isEmpty
    }
    var singleUsage: UInt32? {
        if modifiers.isEmpty { return key }
        return key == nil && modifiers.count == 1 ? modifiers.first?.usage : nil
    }
    var hasRegularKey: Bool { key != nil && key != 0x39 }

    var recordingError: String? {
        guard isValid else { return "This key cannot be remapped." }
        if key == nil, modifiers.count > 1 {
            return "A trigger needs a non-modifier key when two or more modifiers are held."
        }
        if key == 0x39, !modifiers.isEmpty {
            return "Caps Lock cannot be combined with other modifiers."
        }
        return nil
    }
}

enum KeyRuleShape {
    case singleKey, combination, unsupported
}

struct KeyRule: Codable, Equatable {
    let keyboardID: String
    let scope: String?
    let trigger: KeyChord
    let output: KeyChord
    var keyboardName: String? = nil

    var isValid: Bool {
        let parts = keyboardID.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy {
            UInt32($0).map { String($0) } == String($0)
        } && (scope == nil || scope?.isEmpty == false) && shape != .unsupported
    }

    var shape: KeyRuleShape {
        guard trigger.isValid, output.isValid else { return .unsupported }
        if trigger.singleUsage != nil, output.singleUsage != nil { return .singleKey }
        guard trigger.hasRegularKey, output.hasRegularKey else { return .unsupported }
        return .combination
    }

    var recordingError: String? {
        if let error = trigger.recordingError { return error }
        guard shape == .unsupported else { return nil }
        if trigger.singleUsage != nil, !trigger.hasRegularKey, output.hasRegularKey {
            return "A lone modifier cannot send a combination."
        }
        if !output.hasRegularKey {
            return trigger.singleUsage == nil
                ? "A combination cannot send only modifiers."
                : "A modifier output must be a single key."
        }
        return "This output cannot be remapped."
    }
}

struct RemapKeyboard: Equatable, Identifiable {
    let id: String
    let name: String
    var connected: Bool

    var isApple: Bool { ["0", "76", "1452"].contains(String(id.split(separator: ":")[0])) }
    var label: String { name + (connected ? "" : " (not connected)") }
}

func defaultRemapKeyboardID(_ keyboards: [RemapKeyboard], rules: [KeyRule]) -> String? {
    keyboards.first { keyboard in
        keyboard.connected && rules.contains { $0.keyboardID == keyboard.id }
    }?.id ?? keyboards.first { $0.connected && !$0.isApple }?.id ?? keyboards.first?.id
}

struct KeyDefinition {
    let usage: UInt32
    let keycode: Int
    let label: String
}

// Fn has no page-7 usage and is deliberately absent from this table.
let keyDefinitions: [KeyDefinition] = {
    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    let codes = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
                 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
    var keys = letters.enumerated().map {
        KeyDefinition(usage: UInt32(0x04 + $0.offset), keycode: codes[$0.offset],
                      label: String($0.element))
    }
    let digits = Array("1234567890")
    let digitCodes = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
    keys += digits.enumerated().map {
        KeyDefinition(usage: UInt32(0x1E + $0.offset), keycode: digitCodes[$0.offset],
                      label: String($0.element))
    }
    let functions = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109,
                     103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
    keys += functions.enumerated().map {
        KeyDefinition(usage: UInt32(($0.offset < 12 ? 0x3A : 0x68 - 12) + $0.offset),
                      keycode: $0.element, label: "F\($0.offset + 1)")
    }
    let rest: [(UInt32, Int, String)] = [
        (0x28, 36, "Return"), (0x29, 53, "Esc"), (0x2A, 51, "Delete"),
        (0x2B, 48, "Tab"), (0x2C, 49, "Space"), (0x2D, 27, "-"),
        (0x2E, 24, "="), (0x2F, 33, "["), (0x30, 30, "]"),
        (0x31, 42, "\\"), (0x33, 41, ";"), (0x34, 39, "'"),
        (0x35, 50, "`"), (0x36, 43, ","), (0x37, 47, "."),
        (0x38, 44, "/"), (0x39, 57, "Caps Lock"),
        (0x49, 114, "Insert"), (0x4A, 115, "Home"), (0x4B, 116, "Page Up"),
        (0x4C, 117, "Forward Delete"), (0x4D, 119, "End"), (0x4E, 121, "Page Down"),
        (0x4F, 124, "→"), (0x50, 123, "←"), (0x51, 125, "↓"), (0x52, 126, "↑"),
        (0x53, 71, "Clear"), (0x54, 75, "Keypad /"), (0x55, 67, "Keypad *"),
        (0x56, 78, "Keypad -"), (0x57, 69, "Keypad +"), (0x58, 76, "Keypad Enter"),
        (0x59, 83, "Keypad 1"), (0x5A, 84, "Keypad 2"), (0x5B, 85, "Keypad 3"),
        (0x5C, 86, "Keypad 4"), (0x5D, 87, "Keypad 5"), (0x5E, 88, "Keypad 6"),
        (0x5F, 89, "Keypad 7"), (0x60, 91, "Keypad 8"), (0x61, 92, "Keypad 9"),
        (0x62, 82, "Keypad 0"), (0x63, 65, "Keypad ."), (0x64, 10, "§"),
        (0x65, 110, "Menu"), (0x67, 81, "Keypad ="),
        (0xE0, 59, "⌃ Ctrl"), (0xE1, 56, "⇧ Shift"), (0xE2, 58, "⌥ Opt"),
        (0xE3, 55, "⌘ Cmd"), (0xE4, 62, "⌃ Ctrl"), (0xE5, 60, "⇧ Shift"),
        (0xE6, 61, "⌥ Opt"), (0xE7, 54, "⌘ Cmd"),
    ]
    return keys + rest.map { KeyDefinition(usage: $0.0, keycode: $0.1, label: $0.2) }
}()

func keyDefinition(_ usage: UInt32) -> KeyDefinition? {
    keyDefinitions.first { $0.usage == usage }
}

func keyUsage(for keycode: Int) -> UInt32? {
    keyDefinitions.first { $0.keycode == keycode }?.usage
}

func keyEventLabel(_ keycode: Int) -> String {
    if keycode == 63 { return "Fn" }
    return keyUsage(for: keycode).flatMap(keyDefinition)?.label ?? "Key \(keycode)"
}

func keyLabels(_ chord: KeyChord, physicalSource: Bool = false,
               appleKeyboard: Bool = true) -> [String] {
    var labels = KeyModifier.allCases.filter(chord.modifiers.contains).map { modifier in
        if physicalSource, !appleKeyboard, chord.singleUsage != nil {
            if modifier == .option { return "⌥ Alt" }
            if modifier == .command { return "Win" }
        }
        return keyDefinition(modifier.usage)!.label
    }
    if let key = chord.key { labels.append(keyDefinition(key)?.label ?? "Unknown") }
    return labels
}

func effectiveKeyRules(_ rules: [KeyRule], keyboardID: String, bundleID: String?) -> [KeyRule] {
    var result: [KeyRule] = []
    for scope in bundleID.map({ [nil, Optional($0)] }) ?? [nil] {
        for rule in rules where rule.isValid && rule.keyboardID == keyboardID && rule.scope == scope {
            if let index = result.firstIndex(where: { $0.trigger == rule.trigger }) {
                result[index] = rule
            } else {
                result.append(rule)
            }
        }
    }
    return result
}

func resolveHIDMappings(_ rules: [KeyRule], keyboardID: String,
                        bundleID: String?, base: [UInt64: UInt64] = [:]) -> [(src: UInt64, dst: UInt64)] {
    let overrides = effectiveKeyRules(rules, keyboardID: keyboardID, bundleID: bundleID)
        .filter { $0.shape == .singleKey }.flatMap { rule in
            let src = rule.trigger.singleUsage!
            let dst = rule.output.singleUsage!
            let mapping = (src: 0x700000000 | UInt64(src), dst: 0x700000000 | UInt64(dst))
            guard KeyModifier.from(usage: src) != nil else { return [mapping] }
            let rightDestination = KeyModifier.from(usage: dst) == nil ? dst : dst + 4
            return [mapping, (src: 0x700000000 | UInt64(src + 4),
                              dst: 0x700000000 | UInt64(rightDestination))]
        }
    var result = base
    for (src, dst) in overrides { result[src] = dst }
    return result.sorted { $0.key < $1.key }.map { (src: $0.key, dst: $0.value) }
}

func mappedKeycodes(_ mapping: [UInt64: UInt64]) -> Set<Int> {
    Set((Array(mapping.keys) + Array(mapping.values)).compactMap { fullUsage in
        guard fullUsage >> 32 == 7,
              let keycode = keyDefinition(UInt32(truncatingIfNeeded: fullUsage))?.keycode,
              keycode != 57 else { return nil }
        return keycode
    })
}

func systemKeyLabels(_ usage: UInt64, physicalSource: Bool = false,
                     appleKeyboard: Bool = true) -> [String] {
    if usage == 0xFF00000003 || usage == 0xFF0100000003 { return ["Fn"] }
    guard usage >> 32 == 7 else { return ["Unknown key"] }
    return keyLabels(KeyChord(key: UInt32(truncatingIfNeeded: usage)),
                     physicalSource: physicalSource, appleKeyboard: appleKeyboard)
}

func visibleSystemKeyMappings(_ mapping: [UInt64: UInt64]) -> [(src: UInt64, dst: UInt64)] {
    mapping.filter { source, destination in
        let rightModifiers: ClosedRange<UInt64> = 0x7000000E4...0x7000000E7
        return !rightModifiers.contains(source) || !rightModifiers.contains(destination)
            || mapping[source - 4] != destination - 4
    }.sorted { $0.key < $1.key }.map { (src: $0.key, dst: $0.value) }
}

func resolveCombinationRules(_ rules: [KeyRule], keyboardID: String?,
                             bundleID: String?) -> [KeyRule] {
    let ids = keyboardID.map { [$0] } ?? Set(rules.map(\.keyboardID)).sorted()
    return ids.flatMap { effectiveKeyRules(rules, keyboardID: $0, bundleID: bundleID) }
        .filter { $0.shape == .combination }
}

func matchesKeyRule(_ rule: KeyRule, keycode: Int, flags: UInt64) -> Bool {
    rule.shape == .combination
        && rule.trigger.key.flatMap(keyDefinition)?.keycode == keycode
        && flags & KeyModifier.flagMask == rule.trigger.flags
}

func rewriteKeyFlags(_ held: UInt64, trigger: KeyChord, output: KeyChord) -> UInt64 {
    let removed = trigger.modifiers.reduce(trigger.flags) { $0 | $1.deviceFlags }
    let added = output.modifiers.reduce(output.flags) { $0 | $1.leftDeviceFlag }
    return (held & ~removed) | added
}

struct KeyRewrite: Equatable {
    let keycode: Int
    let flags: UInt64
}

struct KeyCombinationState {
    private var held: [Int: KeyRule] = [:]
    var isEmpty: Bool { held.isEmpty }

    mutating func step(keycode: Int, isDown: Bool, isRepeat: Bool,
                       flags: UInt64, rules: [KeyRule]) -> KeyRewrite? {
        var rule = held[keycode]
        if isDown, !isRepeat {
            rule = rules.first { matchesKeyRule($0, keycode: keycode, flags: flags) }
            held[keycode] = rule
        }
        if !isDown { held.removeValue(forKey: keycode) }
        guard let rule, let key = rule.output.key, let output = keyDefinition(key) else { return nil }
        return KeyRewrite(keycode: output.keycode,
                          flags: rewriteKeyFlags(flags, trigger: rule.trigger, output: rule.output))
    }
}

func translateKeyTrigger(_ trigger: KeyChord, rules: [KeyRule], keyboardID: String,
                         scope: String?, base: [UInt64: UInt64] = [:]) -> KeyChord? {
    guard trigger.singleUsage == nil else { return trigger }
    let mapping = Dictionary(uniqueKeysWithValues: resolveHIDMappings(
        rules, keyboardID: keyboardID, bundleID: scope, base: base))
    func mappedUsage(_ usage: UInt32) -> UInt32? {
        let source = 0x700000000 | UInt64(usage)
        let destination = mapping[source] ?? source
        guard destination >> 32 == 7 else { return nil }
        return UInt32(truncatingIfNeeded: destination)
    }
    var modifiers = Set<KeyModifier>()
    for modifier in trigger.modifiers {
        guard let usage = mappedUsage(modifier.usage),
              let mapped = KeyModifier.from(usage: usage) else { return nil }
        modifiers.insert(mapped)
    }
    guard let source = trigger.key, let key = mappedUsage(source), keyDefinition(key) != nil,
          key != 0x39, KeyModifier.from(usage: key) == nil else { return nil }
    return KeyChord(modifiers: modifiers, key: key)
}

struct KeyRecorder {
    private var modifiers = Set<KeyModifier>()
    private var complete = false

    mutating func step(keycode: Int, isDown: Bool, flags: UInt64) -> KeyChord? {
        guard !complete, let usage = keyUsage(for: keycode) else { return nil }
        let held = KeyModifier.from(flags: flags)
        modifiers.formUnion(held)
        if KeyModifier.from(usage: usage) != nil {
            guard held.isEmpty, !modifiers.isEmpty else { return nil }
            complete = true
            return KeyChord(modifiers: modifiers)
        }
        guard isDown else { return nil }
        complete = true
        return KeyChord(modifiers: held, key: usage)
    }
}

func encodeKeyRules(_ rules: [KeyRule]) -> String {
    let data = try! JSONEncoder().encode(rules.filter(\.isValid))
    return String(decoding: data, as: UTF8.self)
}

func decodeKeyRules(_ json: String) -> [KeyRule] {
    guard let entries = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any]
    else { return [] }
    return entries.compactMap { entry in
        guard JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry),
              let rule = try? JSONDecoder().decode(KeyRule.self, from: data),
              rule.isValid else { return nil }
        return rule
    }
}
