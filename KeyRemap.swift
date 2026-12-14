import Cocoa

// All calls run on the main run loop, alongside the taps and refresh timer.
final class KeyRemap {
    private struct RecordingSnapshot {
        let mapping: [UInt64: UInt64]
        let wasManaged: Bool
    }

    private let client: IOHIDEventSystemClient?
    private var active = false
    private var bundleID: String?
    private var managed = Set<String>()
    private var names: [String: String] = [:]
    private var paused = false
    private var recordingSnapshots: [UInt64: RecordingSnapshot] = [:]
    private var retryTimer: Timer?
    private var rules: [KeyRule] = []
    private(set) var healthy = true

    init() {
        client = IOHIDEventSystemClientCreateWithType(kCFAllocatorDefault, .passive, nil)
        if let client {
            IOHIDEventSystemClientScheduleWithRunLoop(
                client, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
    }

    deinit {
        retryTimer?.invalidate()
        if let client {
            IOHIDEventSystemClientUnscheduleWithRunLoop(
                client, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
    }

    func keyboards(rules: [KeyRule]) -> [RemapKeyboard] {
        let attached = services()
        let connected = Set(attached.map { $0.keyboard.id })
        let ids = connected.union(rules.map(\.keyboardID))
        return ids.map {
            let id = $0
            let savedName = rules.first { $0.keyboardID == id && $0.keyboardName != nil }?.keyboardName
            return RemapKeyboard(id: id, name: names[id] ?? savedName ?? "Keyboard \(id)",
                          connected: connected.contains($0))
        }.filter { !$0.name.localizedCaseInsensitiveContains("TouchBar") }.sorted {
            if $0.name == $1.name { return $0.id < $1.id }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func pauseForRecording() -> Bool {
        guard active, !paused, recordingSnapshots.isEmpty, modifiersClear else { return false }
        let attached = services()
        guard attached.allSatisfy({ service, _ in
            serviceID(service) != nil && mappingKeysClear(readMapping(service), [:])
        }) else { return false }
        for (service, keyboard) in attached {
            recordingSnapshots[serviceID(service)!] = RecordingSnapshot(
                mapping: readMapping(service), wasManaged: managed.contains(keyboard.id))
        }
        paused = true
        refresh()
        if !healthy {
            resume()
            return false
        }
        return true
    }

    func readFunctionKeys() -> (enabled: Bool, consistent: Bool) {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication,
                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let saved = (CFPreferencesCopyValue("com.apple.keyboard.fnState" as CFString,
            kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost) as? NSNumber)?.boolValue ?? false
        let live = client.flatMap {
            IOHIDEventSystemClientCopyProperty($0, "HIDFKeyMode" as CFString) as? NSNumber
        }?.boolValue
        return (live ?? saved, live == nil || live == saved)
    }

    func refresh() {
        synchronizeSavedMappings()
        guard active else { return }
        guard client != nil else { healthy = false; return }
        guard modifiersClear else { scheduleRetry(); return }
        retryTimer?.invalidate()
        retryTimer = nil
        var success = true
        var restored = Set<String>()
        var failed = Set<String>()
        let attached = services()
        let attachedIDs = Set(attached.compactMap { serviceID($0.service) })
        recordingSnapshots = recordingSnapshots.filter { attachedIDs.contains($0.key) }
        for (service, keyboard) in attached {
            let hasRules = rules.contains { $0.keyboardID == keyboard.id }
            guard let id = serviceID(service) else { success = false; continue }
            guard paused || hasRules || managed.contains(keyboard.id)
                    || recordingSnapshots[id] != nil else { continue }
            let current = readMapping(service)
            if paused, recordingSnapshots[id] == nil {
                // New arrivals use their saved mapping when recording ends.
                managed.insert(keyboard.id)
            }
            let snapshot = recordingSnapshots[id]
            let restoringUnmanaged = !paused && snapshot?.wasManaged == false
            let desired: [UInt64: UInt64]
            if paused {
                desired = [:]
            } else if restoringUnmanaged, let snapshot {
                desired = snapshot.mapping
            } else if hasRules {
                desired = Dictionary(uniqueKeysWithValues: resolveHIDMappings(
                    rules, keyboardID: keyboard.id, bundleID: bundleID, base: savedMapping(keyboard.id)))
            } else {
                desired = savedMapping(keyboard.id)
            }
            if current != desired, !mappingKeysClear(current, desired) {
                scheduleRetry()
                continue
            }
            if !paused && !restoringUnmanaged { managed.insert(keyboard.id) }
            if writeMapping(desired, to: service) {
                if !paused {
                    recordingSnapshots.removeValue(forKey: id)
                    if !hasRules { restored.insert(keyboard.id) }

                    // Restore the pause snapshot before taking a newly recorded rule's ownership.
                    if restoringUnmanaged && hasRules { scheduleRetry() }
                }
            } else {
                success = false
                failed.insert(keyboard.id)
            }
        }
        managed.subtract(restored.subtracting(failed))
        healthy = success
    }

    @discardableResult
    func restore() -> Bool {
        synchronizeSavedMappings()
        active = false
        paused = false
        retryTimer?.invalidate()
        retryTimer = nil
        var success = true
        for (service, keyboard) in services() {
            guard let id = serviceID(service) else { continue }
            let snapshot = recordingSnapshots[id]
            guard managed.contains(keyboard.id) || snapshot != nil else { continue }
            let target = snapshot?.wasManaged == false ? snapshot!.mapping : savedMapping(keyboard.id)
            if writeMapping(target, to: service) {
                recordingSnapshots.removeValue(forKey: id)
            } else {
                success = false
            }
        }
        if success {
            managed.removeAll()
            recordingSnapshots.removeAll()
        }
        healthy = success
        return success
    }

    func resume() {
        paused = false
        refresh()
    }

    func savedMapping(_ id: String) -> [UInt64: UInt64] {
        // Read the saved ByHost preference, never our own live UserKeyMapping.
        let key = "com.apple.keyboard.modifiermapping.\(id.replacingOccurrences(of: ":", with: "-"))-0"
        return mapping(CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser, kCFPreferencesCurrentHost))
    }

    func setFunctionKeys(_ enabled: Bool, settings: Settings) -> Bool {
        let stored = settings.storeFunctionKeys(enabled)
        guard let client else { return false }
        let applied = IOHIDEventSystemClientSetProperty(
            client, "HIDFKeyMode" as CFString, NSNumber(value: enabled ? 1 : 0))
        let result = readFunctionKeys()
        return stored && applied && result.enabled == enabled && result.consistent
    }

    func start(rules: [KeyRule], bundleID: String?) {
        active = true
        update(rules: rules, bundleID: bundleID)
    }

    func synchronizeSavedMappings() {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication,
                                 kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }

    func update(rules: [KeyRule], bundleID: String?) {
        self.rules = rules
        self.bundleID = bundleID
        refresh()
    }

    private var modifiersClear: Bool {
        CGEventSource.flagsState(.combinedSessionState).rawValue & KeyModifier.flagMask == 0
    }

    private func mapping(_ value: CFTypeRef?) -> [UInt64: UInt64] {
        var result: [UInt64: UInt64] = [:]
        for entry in value as? [[String: UInt64]] ?? [] {
            if let source = entry["HIDKeyboardModifierMappingSrc"],
               let destination = entry["HIDKeyboardModifierMappingDst"] {
                result[source] = destination
            }
        }
        return result
    }

    private func mappingKeysClear(_ old: [UInt64: UInt64], _ new: [UInt64: UInt64]) -> Bool {
        mappedKeycodes(old).union(mappedKeycodes(new)).allSatisfy {
            !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0))
        }
    }

    private func readMapping(_ service: IOHIDServiceClient) -> [UInt64: UInt64] {
        mapping(IOHIDServiceClientCopyProperty(service, "UserKeyMapping" as CFString))
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.refresh() }
        retryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func serviceID(_ service: IOHIDServiceClient) -> UInt64? {
        (IOHIDServiceClientGetRegistryID(service) as? NSNumber)?.uint64Value
    }

    private func services() -> [(service: IOHIDServiceClient, keyboard: RemapKeyboard)] {
        guard let client else { return [] }
        let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
        return services.compactMap { service in
            func number(_ key: String) -> UInt32? {
                (IOHIDServiceClientCopyProperty(service, key as CFString) as? NSNumber)?.uint32Value
            }
            guard number("PrimaryUsagePage") == 1, number("PrimaryUsage") == 6,
                  let vendor = number("VendorID"), let product = number("ProductID") else { return nil }
            let id = "\(vendor):\(product)"
            let name = IOHIDServiceClientCopyProperty(service, "Product" as CFString) as? String
            guard name?.localizedCaseInsensitiveContains("TouchBar") != true else { return nil }
            names[id] = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Keyboard \(id)"
            return (service, RemapKeyboard(id: id, name: names[id]!, connected: true))
        }
    }

    private func writeMapping(_ mapping: [UInt64: UInt64], to service: IOHIDServiceClient) -> Bool {
        if readMapping(service) == mapping { return true }
        let entries = mapping.sorted { $0.key < $1.key }.map {
            ["HIDKeyboardModifierMappingSrc": $0.key, "HIDKeyboardModifierMappingDst": $0.value]
        }
        let written = IOHIDServiceClientSetProperty(service, "UserKeyMapping" as CFString,
                                                    entries as CFArray)
        return written && readMapping(service) == mapping
    }
}
