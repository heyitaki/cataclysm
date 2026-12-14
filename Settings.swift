// Settings: the UserDefaults-backed store behind every panel control.
// Validation happens on every read, not only in the UI: out-of-bounds
// numbers are clamped (scroll multiplier 0.001-100 and pointer speed 0.1-10
// stored as thousandths, lines per notch 1-1000), a
// value of the wrong type or non-finite falls back to its default, and keys
// this version does not know are left untouched so a downgrade keeps a newer
// version's settings. Reads never rewrite storage: a stored multiplier
// outside the slider's range is legal and stays exactly as
// stored, with only the slider parked at the nearer end.
//
// recovery.-prefixed keys are recovery metadata, not preferences. They are
// deliberately absent from Key.all, so resetToDefaults() can never erase the
// only record of the user's real acceleration value while the live property
// is held by the app.
//
// The panel observes this object directly: every preference setter publishes
// before it writes, so a control never shows a value that did not reach
// storage. The telemetry bookkeeping setters stay silent; nothing binds them.

import Combine
import Foundation

final class Settings: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()

    enum Key {
        static let enabled = "app.enabled"
        static let jailEnabled = "jail.enabled"
        static let targetBundleID = "jail.targetBundleID"
        static let targetDisplayName = "jail.targetDisplayName"
        static let accelerationOff = "accel.disabled"
        static let pointerSpeedThousandths = "pointer.speedThousandths"
        static let invertVertical = "scroll.invertVertical"
        static let invertHorizontal = "scroll.invertHorizontal"
        static let flattenNotches = "scroll.flatten"
        static let linesPerNotch = "scroll.linesPerNotch"
        static let mulThousandths = "scroll.mulThousandths"
        static let quitOnLastWindowClose = "apps.quitOnLastWindowClose"
        static let hotkeyKeyCode = "hotkey.keyCode"
        static let hotkeyModifiers = "hotkey.modifiers"
        static let keyRules = "keys.rules"
        static let launchAtLogin = "app.launchAtLogin"
        static let lastRegisteredVersion = "app.lastRegisteredVersion"
        static let telemetryEnabled = "telemetry.enabled"

        // Telemetry bookkeeping (Telemetry.swift), outside Key.all on purpose.
        // The install id and its created date are the heartbeat's identity:
        // a reset that minted a new id would count one Mac as two installs
        // and drop it out of its retention cohort. lastAttempt is the cadence
        // gate; erasing it would send an extra heartbeat right after a reset.
        static let telemetryInstallID = "telemetry.installID"
        static let telemetryInstallCreated = "telemetry.installCreated"
        static let telemetryLastAttempt = "telemetry.lastAttempt"

        // Everything resetToDefaults() erases. recovery.-prefixed keys,
        // lastRegisteredVersion and the telemetry.* bookkeeping above are
        // not preferences: erasing the version would force a needless
        // watcher re-register cycle with its 15s uncovered probe window on
        // the next launch. telemetryEnabled is a preference, so a reset
        // turns the heartbeat back on for a user who had switched it off.
        static let all = [
            enabled, jailEnabled, targetBundleID, targetDisplayName,
            accelerationOff, pointerSpeedThousandths,
            invertVertical, invertHorizontal, flattenNotches,
            linesPerNotch, mulThousandths, quitOnLastWindowClose,
            hotkeyKeyCode, hotkeyModifiers, keyRules, launchAtLogin, telemetryEnabled,
        ]
    }

    // Stored as the target bundle id when no application is chosen. Bundle
    // ids allow only alphanumerics, hyphens, and periods, so this can never
    // collide with a real one, and it is non-empty so the store keeps it
    // instead of falling back to the default target.
    static let noTarget = "(none)"

    enum Default {
        static let targetBundleID = "com.riotgames.LeagueofLegends.GameClient"
        static let targetDisplayName = "League of Legends"
        static let linesPerNotch = 1
        static let mulThousandths = 1_000
        static let pointerSpeedThousandths = 1_000
        // cmd+alt+L, the chord the retired Hammerspoon helper shipped. Raw
        // Carbon values
        // (kVK_ANSI_L, cmdKey | optionKey) so this file needs no Carbon
        // import; the hotkey code that consumes them does.
        static let hotkeyKeyCode = 37
        static let hotkeyModifiers = 0x0100 | 0x0800
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Typed reads with default fallback

    // object(forKey:) plus a conditional cast, never the coercing bool/
    // integer(forKey:) accessors: a hand-edited plist with a string where a
    // number belongs must fall back to the default, not coerce to 0. NSNumber
    // bridges CFBoolean to Int (true becomes 1) and any number to Bool, so
    // the boolean/number distinction is checked explicitly too.
    private func bool(_ key: String, or fallback: Bool) -> Bool {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return fallback }
        return number.boolValue
    }

    private func int(_ key: String, or fallback: Int) -> Int {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = number as? Int else { return fallback }
        return value
    }

    private func finiteDoubleOptional(_ key: String) -> Double? {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = number as? Double, value.isFinite else { return nil }
        return value
    }

    private func nonEmptyOptional(_ key: String) -> String? {
        guard let value = defaults.string(forKey: key), !value.isEmpty else { return nil }
        return value
    }

    // Preference writes publish first, so SwiftUI re-reads after the write.
    private func store(_ value: Any, forKey key: String) {
        objectWillChange.send()
        defaults.set(value, forKey: key)
    }

    // Optional bookkeeping values: nil removes the key rather than storing a
    // null, so "absent" has one representation.
    private func setOrRemove(_ value: Any?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Preferences

    // The master switch: off stops every feature while the app keeps running
    // and keeps its settings.
    var enabled: Bool {
        get { bool(Key.enabled, or: true) }
        set { store(newValue, forKey: Key.enabled) }
    }

    var jailEnabled: Bool {
        get { bool(Key.jailEnabled, or: true) }
        set { store(newValue, forKey: Key.jailEnabled) }
    }

    var targetBundleID: String {
        get { nonEmptyOptional(Key.targetBundleID) ?? Default.targetBundleID }
        set { store(newValue, forKey: Key.targetBundleID) }
    }

    var targetDisplayName: String {
        get { nonEmptyOptional(Key.targetDisplayName) ?? Default.targetDisplayName }
        set { store(newValue, forKey: Key.targetDisplayName) }
    }

    var accelerationOff: Bool {
        get { bool(Key.accelerationOff, or: true) }
        set { store(newValue, forKey: Key.accelerationOff) }
    }

    var pointerSpeedThousandths: Int {
        get {
            clampedPointerSpeedThousandths(
                int(Key.pointerSpeedThousandths, or: Default.pointerSpeedThousandths))
        }
        set {
            store(clampedPointerSpeedThousandths(newValue),
                         forKey: Key.pointerSpeedThousandths)
        }
    }

    var invertVertical: Bool {
        get { bool(Key.invertVertical, or: true) }
        set { store(newValue, forKey: Key.invertVertical) }
    }

    var invertHorizontal: Bool {
        get { bool(Key.invertHorizontal, or: true) }
        set { store(newValue, forKey: Key.invertHorizontal) }
    }

    var flattenNotches: Bool {
        get { bool(Key.flattenNotches, or: true) }
        set { store(newValue, forKey: Key.flattenNotches) }
    }

    var linesPerNotch: Int {
        get { clampedLinesPerNotch(int(Key.linesPerNotch, or: Default.linesPerNotch)) }
        set { store(clampedLinesPerNotch(newValue), forKey: Key.linesPerNotch) }
    }

    var mulThousandths: Int {
        get { clampedMulThousandths(int(Key.mulThousandths, or: Default.mulThousandths)) }
        set { store(clampedMulThousandths(newValue), forKey: Key.mulThousandths) }
    }

    var quitOnLastWindowClose: Bool {
        get { bool(Key.quitOnLastWindowClose, or: true) }
        set { store(newValue, forKey: Key.quitOnLastWindowClose) }
    }

    // The chord validates as a pair (Hotkey.swift's isValidStoredHotkey): a
    // value RegisterEventHotKey could not take without trapping, or a chord
    // the recorder could never produce, falls back to the default chord
    // wholesale so key code and modifiers always describe the same chord.
    private var storedHotkey: (keyCode: Int, modifiers: Int) {
        let keyCode = int(Key.hotkeyKeyCode, or: Default.hotkeyKeyCode)
        let modifiers = int(Key.hotkeyModifiers, or: Default.hotkeyModifiers)
        guard isValidStoredHotkey(keyCode: keyCode, modifiers: modifiers) else {
            return (Default.hotkeyKeyCode, Default.hotkeyModifiers)
        }
        return (keyCode, modifiers)
    }

    var hotkeyKeyCode: Int {
        get { storedHotkey.keyCode }
        set { store(newValue, forKey: Key.hotkeyKeyCode) }
    }

    var hotkeyModifiers: Int {
        get { storedHotkey.modifiers }
        set { store(newValue, forKey: Key.hotkeyModifiers) }
    }

    var keyRules: [KeyRule] {
        get {
            guard let json = defaults.object(forKey: Key.keyRules) as? String else { return [] }
            return decodeKeyRules(json)
        }
        set { store(encodeKeyRules(newValue), forKey: Key.keyRules) }
    }

    // Fn belongs to macOS, so it has no Cataclysm preference or reset key.
    func storeFunctionKeys(_ enabled: Bool) -> Bool {
        objectWillChange.send()
        CFPreferencesSetValue("com.apple.keyboard.fnState" as CFString,
                              NSNumber(value: enabled), kCFPreferencesAnyApplication,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(kCFPreferencesAnyApplication,
                                        kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    // Ships checked: the app
    // fixes acceleration and scroll with defaults, which only holds across
    // reboots if it comes back at login. The stored flag is the preference;
    // SMAppService.mainApp registration is the consumer's job.
    var launchAtLogin: Bool {
        get { bool(Key.launchAtLogin, or: true) }
        set { store(newValue, forKey: Key.launchAtLogin) }
    }

    // nil until the first successful watcher registration records a version;
    // a mismatch with the running build triggers unregister-then-re-register.
    var lastRegisteredVersion: String? {
        get { defaults.string(forKey: Key.lastRegisteredVersion) }
        set { setOrRemove(newValue, forKey: Key.lastRegisteredVersion) }
    }

    // MARK: - Telemetry

    // Heartbeat opt-out. On by default and not exposed in the dropdown; a
    // `defaults write` of telemetry.enabled to false is the only way to turn
    // it off in a release image. Local builds have no heartbeat at all
    // (CataclysmHeartbeat in Info.plist, written by the Makefile).
    var telemetryEnabled: Bool {
        get { bool(Key.telemetryEnabled, or: true) }
        set { defaults.set(newValue, forKey: Key.telemetryEnabled) }
    }

    // Heartbeat bookkeeping owned by Telemetry.swift; this store only
    // persists it. nil means never minted (id, created) or never attempted.
    var telemetryInstallID: String? {
        get { nonEmptyOptional(Key.telemetryInstallID) }
        set { setOrRemove(newValue, forKey: Key.telemetryInstallID) }
    }

    var telemetryInstallCreated: String? {
        get { nonEmptyOptional(Key.telemetryInstallCreated) }
        set { setOrRemove(newValue, forKey: Key.telemetryInstallCreated) }
    }

    // Epoch seconds of the last ping attempt; a wrong type reads as never.
    var telemetryLastAttempt: Double? {
        get { finiteDoubleOptional(Key.telemetryLastAttempt) }
        set { setOrRemove(newValue, forKey: Key.telemetryLastAttempt) }
    }

    // Per-axis snapshots for the scroll tap; flatten, lines, and multiplier
    // are shared across axes, inversion is per axis (the flatten pairing rule
    // applyAxisDeltas depends on).
    var verticalScrollConfig: ScrollAxisConfig {
        ScrollAxisConfig(invert: invertVertical, flatten: flattenNotches,
                         linesPerNotch: linesPerNotch, mulThousandths: mulThousandths)
    }

    var horizontalScrollConfig: ScrollAxisConfig {
        ScrollAxisConfig(invert: invertHorizontal, flatten: flattenNotches,
                         linesPerNotch: linesPerNotch, mulThousandths: mulThousandths)
    }

    // MARK: - Reset

    // "Reset to defaults": erase the settings a person chose,
    // never anything recovery.-prefixed, and leave unknown keys (a newer
    // version's settings) alone. Reapplying the live defaults immediately
    // (holding acceleration off at the default speed again) is the
    // caller's job; this store only owns persistence.
    func resetToDefaults() {
        objectWillChange.send()
        for key in Key.all {
            defaults.removeObject(forKey: key)
        }
    }
}

func clampedPointerSpeedThousandths(_ raw: Int) -> Int {
    min(max(raw, 100), 10_000)
}
