// Last-window observation uses a dedicated run loop to protect the mouse
// taps from unresponsive apps. A listen-only click tap on that run loop
// records which app the user last clicked, so a close-button click on a
// background window counts as the user's close without delaying the click.
// Stale close callbacks are ignored and Space rescans are coalesced. The quit
// decision and window-server veto run on main, with a generation check to
// discard results from before a stop or restart.

import AppKit
import ApplicationServices

// Jail's process-wide timeout is tuned for the tap thread. Window reads need
// more time for busy apps, while a ceiling bounds how long a hung app stalls
// this thread.
private let lastWindowAXTimeout: Float = 1

// After the thread stays busy, activation and launch age may describe a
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
    private var lastClick: (pid: pid_t, time: CFAbsoluteTime)?
    private var menuBarApps: Set<NSRunningApplication> = []
    private var lastIdleWake: CFAbsoluteTime = 0
    private var spaceRescanQueued = false

    private final class WatchedApp {
        let app: NSRunningApplication
        let element: AXUIElement
        let generation: Int
        let firstSeen = Date()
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

    private func check(_ watched: WatchedApp, secondsSinceLaunchAtClose: TimeInterval) {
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
                isRegular: app.activationPolicy == .regular,
                isTerminated: app.isTerminated,
                visibleWindowCount: visibleWindowCount,
                trackedWindowCount: trackedWindowCount,
                serverWindowCount: serverWindowCount(pid: app.processIdentifier),
                wasEverAccessory: wasEverAccessory,
                secondsSinceLaunchAtClose: secondsSinceLaunchAtClose)
            if shouldQuitAfterWindowClose(facts, gameBundleID: gameBundle,
                                          ownBundleID: cataclysmBundleID) {
                app.terminate()
            }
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
            let wasActive = watched.app.isActive
            let secondsSinceClickOnApp = lastClick.flatMap { click in
                click.pid == pid ? CFAbsoluteTimeGetCurrent() - click.time : nil
            }

            // Apps not launched through LaunchServices have no launch date,
            // so the grace counts from when watching began.
            let secondsSinceLaunchAtClose = Date().timeIntervalSince(watched.app.launchDate ?? watched.firstSeen)
            guard closeCanTriggerQuit(closedWindowWasStandard: wasStandard,
                                      wasActiveAtClose: wasActive,
                                      secondsSinceClickOnApp: secondsSinceClickOnApp) else { return }
            watched.pendingCheck?.invalidate()
            watched.pendingCheck = Timer.scheduledTimer(withTimeInterval: lastWindowQuitDelay, repeats: false) {
                [weak self, weak watched] _ in
                guard let self, let watched else { return }
                self.check(watched, secondsSinceLaunchAtClose: secondsSinceLaunchAtClose)
            }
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
            eventsOfInterest: 1 << CGEventType.leftMouseUp.rawValue,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let quitter = Unmanaged<LastWindowQuitter>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = quitter.clickTap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if type == .leftMouseUp {
                    quitter.lastClick = (pid_t(event.getIntegerValueField(.eventTargetUnixProcessID)),
                                         CFAbsoluteTimeGetCurrent())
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
        lastClick = nil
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
