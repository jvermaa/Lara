import AppKit
import ApplicationServices
import Foundation
import VectorCore

/// Why a background sync fired.
public enum ScreenSyncReason: String, Sendable, CaseIterable {
    case started, appActivated, windowChanged, focusChanged, menu, contentChanged, refresh
}

/// Handed to the background sync hook: the new full screen, and the delta that led to it.
/// When `delta.isNewScreen` is true send `snapshot.compactText`; otherwise `delta.compactText` is enough.
public struct ScreenSync: Sendable {
    public var reason: ScreenSyncReason
    public var snapshot: ScreenSnapshot
    public var delta: ScreenDelta
    /// Milliseconds the re-read took, and whether it was a partial one.
    public var readMilliseconds: Double
    public var partial: Bool
    /// The text to append to the model's log for this change.
    public var promptText: String { delta.isNewScreen ? snapshot.compactText : delta.compactText }
}

private let axObserverCallback: AXObserverCallback = { _, element, name, refcon in
    guard let refcon else { return }
    Unmanaged<AXScreenWatcher>.fromOpaque(refcon).takeUnretainedValue().received(name as String, element)
}

/// Keeps `current` up to date from accessibility notifications, re-reading only the element or subtree a
/// notification names. Debounced. Runs its own run-loop thread, so it works with or without a main run loop.
public final class AXScreenWatcher: ScreenWatcher {
    public let source: AXTargetSource
    /// Notifications are gathered for this long before one re-read.
    public var debounce: TimeInterval
    /// After the first change `waitForChange` lets follow-up notifications land for this long.
    public var settle: TimeInterval = 0.05
    /// Background sync hook. Called (on a private serial queue) once at `start` with the full screen, then on
    /// every change whose reason is in `syncReasons`. Push `sync.promptText` into the model cache.
    public var onScreenSync: ((ScreenSync) -> Void)?
    public var syncReasons: Set<ScreenSyncReason> = [.started, .appActivated, .windowChanged, .focusChanged, .menu]

    private static let notifications: [(String, AXEvent.Kind)] = [
        ("AXFocusedUIElementChanged", .focus), ("AXValueChanged", .value), ("AXTitleChanged", .value),
        ("AXFocusedWindowChanged", .full), ("AXMainWindowChanged", .full), ("AXWindowCreated", .full),
        ("AXLoadComplete", .full), ("AXMenuOpened", .menuOpened), ("AXMenuClosed", .menuClosed),
        ("AXSelectedChildrenChanged", .subtree), ("AXSelectedRowsChanged", .subtree),
        ("AXRowCountChanged", .subtree), ("AXLayoutChanged", .subtree), ("AXCreated", .subtree),
        ("AXSheetCreated", .full), ("AXWindowMoved", .full), ("AXWindowResized", .full),
        // Web content changed by page script.
        ("AXLayoutComplete", .subtree), ("AXLiveRegionChanged", .subtree), ("AXLiveRegionCreated", .subtree),
        ("AXElementBusyChanged", .subtree), ("AXExpandedChanged", .subtree),
    ]
    private static let kindByName = Dictionary(uniqueKeysWithValues: notifications.map { ($0.0, $0.1) })

    private let lock = NSLock()
    private let callbacks = DispatchQueue(label: "vector.screen.callbacks")
    private var _current: ScreenSnapshot?
    private var currentGeneration = 0
    private var baseline: ScreenSnapshot?
    private var baselineGeneration = 0
    private var onChange: ((ScreenDelta) -> Void)?
    private var pending: [(AXEvent, ScreenSyncReason, Bool)] = []   // (event, reason, is a follow-up read)
    private var lastFollowUpScheduled = Date.distantPast
    /// Web pages change after the notification that announced the action (script-added results) and often
    /// send nothing for it. After any change or `mark()` in a window holding web content, the web area alone
    /// is re-read at these delays (seconds) and a delta is emitted if it differs. Empty disables it.
    public var webFollowUpDelays: [TimeInterval] = [0.3, 1.0]
    /// When true, every notification is kept in `notificationLog` as "name role" (diagnostics).
    public var recordNotifications = false
    public private(set) var notificationLog: [String] = []
    private var flushScheduled = false
    private var changeCount = 0
    private var running = false

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var timer: CFRunLoopTimer?
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private var workspaceToken: NSObjectProtocol?

    /// Notifications received / re-reads done since start (for measurements).
    public private(set) var notificationCount = 0
    public private(set) var partialReads = 0
    public private(set) var fullReads = 0
    public private(set) var lastReadMilliseconds = 0.0
    public private(set) var lastReadWasPartial = false

    public init(source: AXTargetSource = AXTargetSource(), debounce: TimeInterval = 0.03) {
        self.source = source; self.debounce = debounce
    }
    deinit { stop() }

    public var current: ScreenSnapshot? { lock.lock(); defer { lock.unlock() }; return _current }

    // MARK: ScreenWatcher

    public func start(onChange: @escaping (ScreenDelta) -> Void) throws {
        stop()
        let first = try source.queue.sync { try source.readFull() }
        lock.lock()
        self.onChange = onChange
        _current = first.snapshot; baseline = first.snapshot
        currentGeneration = source.generation; baselineGeneration = currentGeneration
        running = true
        lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            let rl = CFRunLoopGetCurrent()
            self.runLoop = rl
            // Keeps the loop alive and catches app switches even when no workspace notification arrives.
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.25, 0.25, 0, 0) { [weak self] _ in
                self?.checkFrontmost()
            }
            self.timer = timer
            CFRunLoopAddTimer(rl, timer, .defaultMode)
            self.attach(self.source.currentPID)
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "vector.screen.observer"
        t.start()
        thread = t
        ready.wait()

        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] _ in
            self?.onRunLoop { self?.checkFrontmost() }
        }
        let sync = ScreenSync(reason: .started, snapshot: first.snapshot,
                              delta: ScreenDiff.delta(from: nil, to: first.snapshot),
                              readMilliseconds: source.lastStats.milliseconds, partial: false)
        callbacks.async { [weak self] in
            guard let self, self.syncReasons.contains(.started) else { return }
            self.onScreenSync?(sync)
        }
    }

    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false; onChange = nil; pending = []
        lock.unlock()
        if let t = workspaceToken { NSWorkspace.shared.notificationCenter.removeObserver(t); workspaceToken = nil }
        guard wasRunning, let rl = runLoop else { return }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
            detach()
            if let timer { CFRunLoopTimerInvalidate(timer) }
            timer = nil
            CFRunLoopStop(rl)
            done.signal()
        }
        CFRunLoopWakeUp(rl)
        _ = done.wait(timeout: .now() + 1)
        runLoop = nil; thread = nil
    }

    /// Full re-read now. Returns the delta against `current` as it was.
    public func refresh() async throws -> ScreenDelta {
        try await withCheckedThrowingContinuation { c in
            source.queue.async { [self] in
                c.resume(with: Result {
                    let r = try source.readFull()
                    fullReads += 1
                    lock.lock()
                    let old = _current
                    let d = ScreenDiff.delta(from: old, to: r.snapshot, newScreen: old == nil ? true : r.newScreen)
                    _current = r.snapshot; currentGeneration = source.generation
                    baseline = r.snapshot; baselineGeneration = currentGeneration
                    changeCount += 1
                    lock.unlock()
                    return d
                })
            }
        }
    }

    /// Forget changes seen so far: call just before sending an action, so the next `waitForChange`
    /// reports only what that action caused.
    public func mark() {
        lock.lock(); baseline = _current; baselineGeneration = currentGeneration; lock.unlock()
        scheduleWebFollowUps()
    }

    /// Re-read just the web area a little later (see `webFollowUpDelays`).
    private func scheduleWebFollowUps() {
        lock.lock()
        let due = running && !webFollowUpDelays.isEmpty && Date().timeIntervalSince(lastFollowUpScheduled) > 0.25
        if due { lastFollowUpScheduled = Date() }
        let delays = webFollowUpDelays
        lock.unlock()
        guard due else { return }
        for d in delays {
            source.queue.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let self, let web = self.source.webAreaOnQueue() else { return }
                self.enqueue(AXEvent(kind: .subtree, element: web), .contentChanged, followUp: true)
            }
        }
    }

    /// Changes since the last `mark()` / `waitForChange` / `refresh`, without waiting. Does not consume them.
    public func pendingChange() -> ScreenDelta? {
        lock.lock(); defer { lock.unlock() }
        return pendingLocked()
    }

    /// Returns as soon as the screen differs from what was last reported (immediately if it already does).
    /// On timeout the screen is read once in full, so nil really means nothing changed.
    public func waitForChange(timeout: TimeInterval) async -> ScreenDelta? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pendingChange() != nil {
                // Let the rest of a burst land (a menu opening, a page filling in).
                let settleEnd = Date().addingTimeInterval(0.3)
                try? await Task.sleep(nanoseconds: UInt64(settle * 1e9))
                while busy(), Date() < settleEnd { try? await Task.sleep(nanoseconds: 10_000_000) }
                return consume()
            }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        // Nothing was notified: check once directly (not every change sends a notification).
        let (base, baseGen) = baselineState()
        guard (try? await refresh()) != nil else { return nil }
        return deltaSince(base, baseGen)
    }

    private func baselineState() -> (ScreenSnapshot?, Int) {
        lock.lock(); defer { lock.unlock() }
        return (baseline, baselineGeneration)
    }
    private func deltaSince(_ base: ScreenSnapshot?, _ baseGen: Int) -> ScreenDelta? {
        lock.lock(); defer { lock.unlock() }
        guard let now = _current else { return nil }
        let d = ScreenDiff.delta(from: base, to: now, newScreen: base == nil ? true : baseGen != currentGeneration)
        return d.isEmpty && !ScreenDiff.titlesChanged(from: base, to: now) ? nil : d
    }

    // MARK: Internals

    private func pendingLocked() -> ScreenDelta? {
        guard let now = _current else { return nil }
        let d = ScreenDiff.delta(from: baseline, to: now, newScreen: baseline == nil ? true : baselineGeneration != currentGeneration)
        return d.isEmpty && !ScreenDiff.titlesChanged(from: baseline, to: now) ? nil : d
    }
    private func consume() -> ScreenDelta? {
        lock.lock(); defer { lock.unlock() }
        let d = pendingLocked()
        baseline = _current; baselineGeneration = currentGeneration
        return d
    }
    private func busy() -> Bool { lock.lock(); defer { lock.unlock() }; return flushScheduled }

    private func onRunLoop(_ block: @escaping () -> Void) {
        guard let rl = runLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    /// Observer thread: follow the frontmost app.
    private func checkFrontmost() {
        guard let pid = source.pinnedPID ?? AX.frontmostPID(), pid != getpid(), pid != observedPID else { return }
        attach(pid)
        enqueue(AXEvent(kind: .full, element: nil), .appActivated)
    }

    private func detach() {
        if let o = observer, let rl = runLoop {
            CFRunLoopRemoveSource(rl, AXObserverGetRunLoopSource(o), .defaultMode)
        }
        observer = nil
    }

    private func attach(_ pid: pid_t) {
        detach()
        observedPID = pid
        guard pid > 0, pid != getpid(), let rl = runLoop else { return }     // never observe our own process
        var o: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &o) == .success, let obs = o else { return }
        let app = AXUIElementCreateApplication(pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for (name, _) in Self.notifications { AXObserverAddNotification(obs, app, name as CFString, me) }
        CFRunLoopAddSource(rl, AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    fileprivate func received(_ name: String, _ element: AXUIElement) {
        guard let kind = Self.kindByName[name] else { return }
        if recordNotifications {
            let role = AX.string(element, "AXRole")
            lock.lock(); if notificationLog.count < 400 { notificationLog.append("\(name) \(role)") }; lock.unlock()
        }
        let reason: ScreenSyncReason
        switch kind {
        case .focus: reason = .focusChanged
        case .full: reason = .windowChanged
        case .menuOpened, .menuClosed: reason = .menu
        default: reason = .contentChanged
        }
        // A window that only moved or resized is the same screen with new frames: full read, but not "new".
        enqueue(AXEvent(kind: kind, element: element), name == "AXWindowMoved" || name == "AXWindowResized" ? .contentChanged : reason)
    }

    private func enqueue(_ e: AXEvent, _ reason: ScreenSyncReason, followUp: Bool = false) {
        lock.lock()
        guard running else { lock.unlock(); return }
        notificationCount += 1
        pending.append((e, reason, followUp))
        let schedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        if schedule { source.queue.asyncAfter(deadline: .now() + debounce) { [weak self] in self?.flush() } }
    }

    /// On the source queue: one re-read for everything gathered during the debounce window.
    private func flush() {
        lock.lock()
        let batch = pending
        pending = []
        flushScheduled = false
        let old = _current
        let isRunning = running
        lock.unlock()
        guard isRunning, !batch.isEmpty else { return }

        if batch.contains(where: { !$0.2 }) { scheduleWebFollowUps() }
        let applied = source.apply(batch.map(\.0))
        guard let new = applied.snapshot else { return }
        let stats = source.lastStats
        var delta = ScreenDiff.delta(from: old, to: new, newScreen: old == nil ? true : applied.newScreen)
        // A delta longer than the screen itself is cheaper to send as the screen.
        if !delta.isNewScreen, !new.targets.isEmpty,
           delta.added.count + delta.removed.count + delta.changed.count > new.targets.count {
            delta = ScreenDelta(appName: new.appName, windowTitle: new.windowTitle, menuTitle: new.menuTitle,
                                added: new.targets, isNewScreen: true)
        }
        let order: [ScreenSyncReason] = [.appActivated, .windowChanged, .menu, .focusChanged, .contentChanged]
        let reasons = Set(batch.map(\.1))
        let reason = order.first { reasons.contains($0) } ?? .contentChanged

        lock.lock()
        if applied.full { fullReads += 1 } else { partialReads += 1 }
        lastReadMilliseconds = stats.milliseconds; lastReadWasPartial = !applied.full
        let changed = !delta.isEmpty || ScreenDiff.titlesChanged(from: old, to: new)
        _current = new; currentGeneration = source.generation
        if changed { changeCount += 1 }
        let cb = onChange
        lock.unlock()
        guard changed else { return }
        let sync = ScreenSync(reason: reason, snapshot: new, delta: delta, readMilliseconds: stats.milliseconds,
                              partial: !applied.full)
        callbacks.async { [weak self] in
            cb?(delta)
            if let self, self.syncReasons.contains(reason) { self.onScreenSync?(sync) }
        }
    }
}
