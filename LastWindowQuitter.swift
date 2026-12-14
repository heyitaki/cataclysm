// Last-window observation uses a dedicated run loop to protect the mouse
// taps from unresponsive apps. A close-button press on the destroyed window
// or Command-W in the frontmost app can start a quit check. An app hiding
// right after a close action also starts a check.
// Stale close callbacks are ignored and Space rescans are coalesced. The quit
// decision retries the window-server veto while the closed window fades,
// with a generation check to discard results from before a stop or restart.

import AppKit
import ApplicationServices
import os

// The key tap writes on main while clicks and close callbacks use the AX thread.
private let lastManualClose = OSAllocatedUnfairLock<ManualClose<AXUIElement>?>(uncheckedState: nil)

func noteKeyDown(closesWindow: Bool) {
    precondition(Thread.isMainThread)
    guard closesWindow else {
        lastManualClose.withLockUnchecked { $0?.laterInput = true }
        return
    }
    let close = NSWorkspace.shared.frontmostApplication.map {
        ManualClose<AXUIElement>(pid: $0.processIdentifier, window: nil, time: CFAbsoluteTimeGetCurrent())
    }
    lastManualClose.withLockUnchecked { $0 = close }
    if let close { recordServerWindowCount(pid: close.pid, time: close.time) }
}

// Count at the close because hiding removes every server window,
// including windows on Spaces AX never listed.
private func recordServerWindowCount(pid: pid_t, time: CFAbsoluteTime) {
    DispatchQueue.main.async {
        let count = serverWindowCount(pid: pid)
        lastManualClose.withLockUnchecked { close in
            guard close?.pid == pid, close?.time == time else { return }
            close?.serverWindowCountAtClose = count
        }
    }
}

// Jail's process-wide timeout is tuned for the tap thread. Window reads need
// more time for busy apps, while a ceiling bounds how long a hung app stalls
// this thread.
private let lastWindowAXTimeout: Float = 1

// After the thread stays busy, activation and input times may describe a
// later state than the close. Those callbacks must never start a check.
private let lastWindowCallbackLagLimit: CFAbsoluteTime = 0.25

private let slsWindowIteratorGetTags = skyLight.flatMap { dlsym($0, "SLSWindowIteratorGetTags") }
    .map { unsafeBitCast($0, to: (@convention(c) (CFTypeRef) -> UInt64).self) }
private let slsWindowIteratorGetAttributes = skyLight.flatMap { dlsym($0, "SLSWindowIteratorGetAttributes") }
    .map { unsafeBitCast($0, to: (@convention(c) (CFTypeRef) -> UInt32).self) }
private let slsWindowIteratorGetParentID = skyLight.flatMap { dlsym($0, "SLSWindowIteratorGetParentID") }
    .map { unsafeBitCast($0, to: (@convention(c) (CFTypeRef) -> UInt32).self) }

func serverWindowCount(pid: pid_t) -> Int? {
    precondition(Thread.isMainThread)
    guard let mainConnectionID = slsMainConnectionID,
          let queryWindows = slsWindowQueryWindows,
          let copyWindows = slsWindowQueryResultCopyWindows,
          let advance = slsWindowIteratorAdvance,
          let getTags = slsWindowIteratorGetTags,
          let getAttributes = slsWindowIteratorGetAttributes,
          let getParentID = slsWindowIteratorGetParentID,
          let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
              as? [[String: Any]] else { return nil }
    let ids = windows.compactMap { info -> NSNumber? in
        guard info[kCGWindowOwnerPID as String] as? pid_t == pid else { return nil }
        return info[kCGWindowNumber as String] as? NSNumber
    }
    guard !ids.isEmpty else { return 0 }
    guard let query = queryWindows(mainConnectionID(), ids as CFArray, UInt32(ids.count))?
              .takeRetainedValue(),
          let iterator = copyWindows(query)?.takeRetainedValue() else { return nil }
    var count = 0
    while advance(iterator) {
        if isServerWindowReal(tags: getTags(iterator), attributes: getAttributes(iterator),
                              parentID: getParentID(iterator)) {
            count += 1
        }
    }
    return count
}

final class LastWindowQuitter {
    private var running = false
    private var generation = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var axThread: Thread?
    private var axRunLoop: CFRunLoop?
    private var queuedWork: [() -> Void] = []

    // Only the AX thread touches app entries, timers and click tracking.
    private var apps: [pid_t: WatchedApp] = [:]
    private var clickTap: CFMachPort?
    private var clickTapSource: CFRunLoopSource?
    private lazy var systemWideElement: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, lastWindowAXTimeout)
        return element
    }()
    private var menuBarApps: Set<NSRunningApplication> = []
    private var lastIdleWake: CFAbsoluteTime = 0
    private var spaceRescanQueued = false

    private final class WatchedApp {
        let app: NSRunningApplication
        let element: AXUIElement
        let generation: Int
        var observer: AXObserver?
        var windows: [AXUIElement: Bool] = [:]
        var unregisteredWindows: Set<AXUIElement> = []
        var pendingCheck: Timer?
        var registrationRetry: Timer?
        var registrationRetryDelay: TimeInterval = 0.5

        init(app: NSRunningApplication, generation: Int) {
            self.app = app
            self.generation = generation
            element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, lastWindowAXTimeout)
        }
    }

    func start() {
        precondition(Thread.isMainThread)
        guard !running else { return }
        running = true
        generation += 1
        let generation = generation
        startAXThread()

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(center.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let self, self.running, self.generation == generation else { return }
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication
                self.enqueue {
                    if name == NSWorkspace.activeSpaceDidChangeNotification {
                        self.queueSpaceRescan()
                    } else if let app {
                        if name == NSWorkspace.didTerminateApplicationNotification {
                            self.menuBarApps.remove(app)
                            if self.apps[app.processIdentifier]?.app == app {
                                self.unwatch(app.processIdentifier)
                            }
                        } else if name == NSWorkspace.didHideApplicationNotification {
                            let pid = app.processIdentifier
                            guard let watched = self.apps[pid], watched.app == app,
                                  watched.observer != nil, watched.windows.values.contains(true),
                                  let close = self.take(pid, closedWindow: nil) else { return }
                            self.scheduleCheck(watched, closeHidApp: true,
                                               serverWindowCountAtClose: close.serverWindowCountAtClose)
                        } else {
                            self.watch(app, generation: generation)
                        }
                    }
                }
            })
        }
        let runningApps = NSWorkspace.shared.runningApplications
        enqueue {
            self.startClickTap()
            self.menuBarApps = self.menuBarApps.filter { !$0.isTerminated }
            for app in runningApps { self.watch(app, generation: generation) }
        }
    }

    func stop() {
        precondition(Thread.isMainThread)
        guard running else { return }
        running = false
        generation += 1
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        enqueue {
            self.stopClickTap()
            for pid in Array(self.apps.keys) { self.unwatch(pid) }
        }
    }

    private func check(_ watched: WatchedApp, closedAt: CFAbsoluteTime, closeHidApp: Bool,
                       serverWindowCountAtClose: Int?) {
        guard apps[watched.app.processIdentifier] === watched else { return }
        watched.pendingCheck = nil
        let windows = rescan(watched)
        prune(watched)
        let app = watched.app
        let visibleWindowCount = watched.unregisteredWindows.isEmpty ? windows?.count : nil
        let trackedWindowCount = watched.windows.count
        let wasEverAccessory = menuBarApps.contains(app)
        let generation = watched.generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation else { return }
            let facts = LastWindowFacts(
                bundleID: app.bundleIdentifier,
                isAccessory: app.activationPolicy == .accessory,
                isTerminated: app.isTerminated,
                isHidden: app.isHidden,
                closeHidApp: closeHidApp,
                serverWindowCountAtClose: serverWindowCountAtClose,
                visibleWindowCount: visibleWindowCount,
                trackedWindowCount: trackedWindowCount,
                serverWindowCount: nil,
                wasEverAccessory: wasEverAccessory)
            self.checkServerWindows(app, facts: facts, closedAt: closedAt, generation: generation)
        }
    }

    private func checkServerWindows(_ app: NSRunningApplication, facts: LastWindowFacts,
                                    closedAt: CFAbsoluteTime, generation: Int) {
        guard self.generation == generation else { return }
        var facts = facts
        facts.serverWindowCount = serverWindowCount(pid: app.processIdentifier)
        if shouldQuitAfterWindowClose(facts, gameBundleID: gameBundle,
                                      ownBundleID: cataclysmBundleID) {
            app.terminate()
            return
        }
        facts.serverWindowCount = 0
        guard shouldQuitAfterWindowClose(facts, gameBundleID: gameBundle,
                                         ownBundleID: cataclysmBundleID),
              CFAbsoluteTimeGetCurrent() - closedAt < lastWindowServerSettleTime else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + lastWindowServerRetryInterval) { [weak self] in
            self?.checkServerWindows(app, facts: facts, closedAt: closedAt, generation: generation)
        }
    }

    private func enqueue(_ work: @escaping () -> Void) {
        precondition(Thread.isMainThread)
        guard let axRunLoop else {
            queuedWork.append(work)
            return
        }
        CFRunLoopPerformBlock(axRunLoop, CFRunLoopMode.defaultMode.rawValue, work)
        CFRunLoopWakeUp(axRunLoop)
    }

    private func handle(_ observer: AXObserver, element: AXUIElement, notification: CFString) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let watched = apps[pid], watched.observer == observer else { return }
        if notification as String == kAXWindowCreatedNotification {
            track(element, in: watched)
        } else if notification as String == kAXUIElementDestroyedNotification {
            guard let wasStandard = watched.windows.removeValue(forKey: element) else { return }
            guard CFAbsoluteTimeGetCurrent() - lastIdleWake < lastWindowCallbackLagLimit else { return }
            guard wasStandard, take(pid, closedWindow: element) != nil else { return }
            scheduleCheck(watched, closeHidApp: false, serverWindowCountAtClose: nil)
        }
    }

    private func prune(_ watched: WatchedApp) {
        for window in Array(watched.windows.keys) {
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role)
                == .invalidUIElement {
                watched.windows.removeValue(forKey: window)
            }
        }
    }

    private func queueSpaceRescan() {
        guard !spaceRescanQueued else { return }
        spaceRescanQueued = true
        CFRunLoopPerformBlock(CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue) {
            self.spaceRescanQueued = false
            for watched in self.apps.values where watched.observer != nil {
                self.rescan(watched)
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetCurrent())
    }

    private func register(_ watched: WatchedApp) -> Bool {
        if watched.observer != nil { return true }
        var observer: AXObserver?
        let result = AXObserverCreate(watched.app.processIdentifier, { observer, element, name, refcon in
            guard let refcon else { return }
            Unmanaged<LastWindowQuitter>.fromOpaque(refcon).takeUnretainedValue()
                .handle(observer, element: element, notification: name)
        }, &observer)
        guard result == .success, let observer else { return false }
        let registration = AXObserverAddNotification(
            observer, watched.element, kAXWindowCreatedNotification as CFString,
            Unmanaged.passUnretained(self).toOpaque())
        guard registration == .success || registration == .notificationAlreadyRegistered
        else { return false }
        watched.observer = observer
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        return true
    }

    @discardableResult
    private func rescan(_ watched: WatchedApp) -> [AXUIElement]? {
        if watched.app.activationPolicy == .accessory { menuBarApps.insert(watched.app) }
        guard register(watched) else {
            scheduleRegistrationRetry(watched)
            return nil
        }
        watched.registrationRetry?.invalidate()
        watched.registrationRetry = nil
        watched.registrationRetryDelay = 0.5
        guard case .success(let ref) = axRead(watched.element, kAXWindowsAttribute),
              let windows = ref as? [AXUIElement] else { return nil }
        for window in windows + Array(watched.unregisteredWindows.subtracting(windows)) {
            track(window, in: watched)
        }
        return windows
    }

    private func scheduleCheck(_ watched: WatchedApp, closeHidApp: Bool,
                               serverWindowCountAtClose: Int?) {
        let closedAt = CFAbsoluteTimeGetCurrent()
        watched.pendingCheck?.invalidate()
        watched.pendingCheck = Timer.scheduledTimer(withTimeInterval: lastWindowQuitDelay, repeats: false) {
            [weak self, weak watched] _ in
            guard let self, let watched else { return }
            self.check(watched, closedAt: closedAt, closeHidApp: closeHidApp,
                       serverWindowCountAtClose: serverWindowCountAtClose)
        }
    }

    private func scheduleRegistrationRetry(_ watched: WatchedApp) {
        // The backoff ends after a few tries: an app that never answers is
        // retried only when it is activated, not on a timer forever.
        guard watched.registrationRetry == nil, !watched.app.isTerminated,
              watched.registrationRetryDelay <= 8,
              apps[watched.app.processIdentifier] === watched else { return }
        watched.registrationRetry = Timer.scheduledTimer(withTimeInterval: watched.registrationRetryDelay,
                                                         repeats: false) {
            [weak self, weak watched] _ in
            guard let self, let watched,
                  self.apps[watched.app.processIdentifier] === watched else { return }
            watched.registrationRetry = nil
            self.rescan(watched)
        }
        watched.registrationRetryDelay *= 2
    }

    private func startAXThread() {
        guard axThread == nil else { return }
        let thread = Thread {
            let runLoop = CFRunLoopGetCurrent()!
            var context = CFRunLoopSourceContext()
            context.perform = { _ in }
            let parkingSource = CFRunLoopSourceCreate(nil, 0, &context)!
            CFRunLoopAddSource(runLoop, parkingSource, .defaultMode)
            DispatchQueue.main.async {
                self.axRunLoop = runLoop
                let work = self.queuedWork
                self.queuedWork.removeAll()
                for action in work { self.enqueue(action) }
            }
            var waitStarted: CFAbsoluteTime = 0
            let idleObserver = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue,
                true, 0) { _, activity in
                let now = CFAbsoluteTimeGetCurrent()
                if activity == .beforeWaiting {
                    waitStarted = now
                } else if now - waitStarted > 0.001 {
                    self.lastIdleWake = now
                }
            }!
            CFRunLoopAddObserver(runLoop, idleObserver, .defaultMode)
            CFRunLoopRun()
        }
        thread.name = "Cataclysm last-window Accessibility"
        axThread = thread
        thread.start()
    }

    private func startClickTap() {
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: 1 << CGEventType.leftMouseDown.rawValue,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let quitter = Unmanaged<LastWindowQuitter>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = quitter.clickTap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if type == .leftMouseDown {
                    lastManualClose.withLockUnchecked { $0?.laterInput = true }
                    let time = CFAbsoluteTimeGetCurrent()
                    let pid = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
                    guard let watched = quitter.apps[pid], watched.observer != nil,
                          !quitter.menuBarApps.contains(watched.app) else {
                        return Unmanaged.passUnretained(event)
                    }
                    let windowID = event.getIntegerValueField(.mouseEventWindowUnderMousePointer)

                    // This API takes raw window IDs, so the array must not retain them as objects.
                    var windowPointer = UnsafeRawPointer(bitPattern: Int(windowID))
                    guard let windowIDs = CFArrayCreate(kCFAllocatorDefault, &windowPointer, 1, nil),
                          let windows = CGWindowListCreateDescriptionFromArray(windowIDs)
                              as? [[String: Any]],
                          let bounds = windows.first?[kCGWindowBounds as String] as? [String: Any],
                          let windowBounds = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                          isInWindowButtonArea(event.location, windowBounds: windowBounds) else {
                        return Unmanaged.passUnretained(event)
                    }

                    // Listen-only keeps the hit test from delaying the click. The area check
                    // spares ordinary clicks, games included, any AX calls. Test on mouse down
                    // because the window is gone after mouse up.
                    var hit: AXUIElement?
                    var hitPID: pid_t = 0
                    guard AXUIElementCopyElementAtPosition(quitter.systemWideElement,
                              Float(event.location.x), Float(event.location.y), &hit) == .success,
                          let hit, AXUIElementGetPid(hit, &hitPID) == .success, hitPID == pid,
                          case .success(kAXCloseButtonSubrole) = axString(hit, kAXSubroleAttribute),
                          case .success(let window?) = axElement(hit, kAXWindowAttribute) else {
                        return Unmanaged.passUnretained(event)
                    }
                    lastManualClose.withLockUnchecked {
                        $0 = ManualClose(pid: pid, window: window, time: time)
                    }
                    recordServerWindowCount(pid: pid, time: time)
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        clickTap = tap
        clickTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), clickTapSource, .defaultMode)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func stopClickTap() {
        if let tap = clickTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = clickTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .defaultMode)
        }
        clickTap = nil
        clickTapSource = nil
    }

    private func take(_ pid: pid_t, closedWindow: AXUIElement?) -> ManualClose<AXUIElement>? {
        lastManualClose.withLockUnchecked { close in
            guard manualClose(close, appliesTo: pid, closedWindow: closedWindow,
                              now: CFAbsoluteTimeGetCurrent()) else { return nil }
            defer { close = nil }
            return close
        }
    }

    private func track(_ window: AXUIElement, in watched: WatchedApp) {
        // Equal AX references do not share a timeout, so set it on every
        // received reference even when its window is already tracked.
        AXUIElementSetMessagingTimeout(window, lastWindowAXTimeout)
        if watched.windows[window] != nil {
            watched.unregisteredWindows.remove(window)
            return
        }
        guard let observer = watched.observer else { return }
        let registration = AXObserverAddNotification(
            observer, window, kAXUIElementDestroyedNotification as CFString,
            Unmanaged.passUnretained(self).toOpaque())
        if registration == .invalidUIElement {
            watched.unregisteredWindows.remove(window)
            return
        }
        guard registration == .success || registration == .notificationAlreadyRegistered else {
            // A failed registration must not lose a window that later moves
            // to another Space. Retry it on rescans, retaining unknown ones.
            watched.unregisteredWindows.insert(window)
            return
        }
        if case .success(kAXStandardWindowSubrole) = axString(window, kAXSubroleAttribute) {
            watched.windows[window] = true
        } else {
            watched.windows[window] = false
        }
        watched.unregisteredWindows.remove(window)
    }

    private func unwatch(_ pid: pid_t) {
        guard let watched = apps.removeValue(forKey: pid) else { return }
        watched.pendingCheck?.invalidate()
        watched.registrationRetry?.invalidate()
        if let observer = watched.observer {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
    }

    private func watch(_ app: NSRunningApplication, generation: Int) {
        let pid = app.processIdentifier
        let policy = app.activationPolicy
        guard !app.isTerminated, policy != .prohibited,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        if let watched = apps[pid], watched.app == app {
            rescan(watched)
            return
        }
        unwatch(pid)
        if declaresMenuBarApp(app.bundleURL.flatMap { Bundle(url: $0) }?.infoDictionary) {
            menuBarApps.insert(app)
        }
        let watched = WatchedApp(app: app, generation: generation)
        apps[pid] = watched
        rescan(watched)
    }
}
