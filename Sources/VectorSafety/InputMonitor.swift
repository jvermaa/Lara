import Foundation
import CoreGraphics
import VectorCore

/// Listen-only CGEventTap on a private thread. It only reports; it never alters or swallows events.
/// Needs the Input Monitoring permission (System Settings > Privacy & Security) for the host process.
public final class InputMonitor: @unchecked Sendable {
    public enum Status: Equatable, Sendable {
        case stopped
        case running
        case unavailable(String)
    }

    private let lock = NSLock()
    private var _status: Status = .stopped
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var tap: CFMachPort?
    private var handler: ((InputEvent) -> Void)?
    /// Also treat events posted by this very process as the agent's (extra safety net; off by default so a
    /// test harness in the same process can play the human).
    public var ownProcessIsSynthetic = false

    public init() {}
    deinit { stop() }

    public var status: Status { lock.lock(); defer { lock.unlock() }; return _status }

    /// Starts the tap. `handler` runs on the monitor thread for every observed event.
    /// Returns the resulting status (`.unavailable` when the permission is missing).
    @discardableResult
    public func start(handler: @escaping (InputEvent) -> Void) -> Status {
        stop()
        lock.lock(); self.handler = handler; lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            self.runTap(ready: ready)
        }
        t.name = "vector.safety.input-monitor"
        t.qualityOfService = .userInteractive
        lock.lock(); thread = t; lock.unlock()
        t.start()
        _ = ready.wait(timeout: .now() + 3)
        return status
    }

    public func stop() {
        lock.lock()
        let rl = runLoop, tp = tap
        runLoop = nil; tap = nil; thread = nil; handler = nil
        if _status == .running { _status = .stopped }
        lock.unlock()
        if let tp { CGEvent.tapEnable(tap: tp, enable: false); CFMachPortInvalidate(tp) }
        if let rl { CFRunLoopStop(rl) }
    }

    private static let mask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        return types.reduce(0) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
    }()

    private func runTap(ready: DispatchSemaphore) {
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            Unmanaged<InputMonitor>.fromOpaque(info).takeUnretainedValue().receive(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: Self.mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            lock.lock()
            _status = .unavailable("CGEventTap could not be created: grant Input Monitoring (and Accessibility) to this app or terminal")
            lock.unlock()
            ready.signal()
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        let rl = CFRunLoopGetCurrent()
        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        lock.lock(); tap = port; runLoop = rl; _status = .running; lock.unlock()
        ready.signal()
        CFRunLoopRun()
        CFRunLoopRemoveSource(rl, source, .commonModes)
    }

    fileprivate func receive(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock(); let tp = tap; lock.unlock()
            if let tp { CGEvent.tapEnable(tap: tp, enable: true) }
            return
        }
        guard let ev = Self.classify(type: type, event: event, ownProcessIsSynthetic: ownProcessIsSynthetic) else { return }
        lock.lock(); let h = handler; lock.unlock()
        h?(ev)
    }

    static let escapeKeyCode: Int64 = 53

    /// Reduce a CGEvent to an `InputEvent`; nil for events that are not input we care about.
    static func classify(type: CGEventType, event: CGEvent, ownProcessIsSynthetic: Bool = false) -> InputEvent? {
        let synthetic = SyntheticInput.isMarked(event)
            || (ownProcessIsSynthetic && event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()))
        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            return InputEvent(code == escapeKeyCode ? .escapeDown : .keyDown, isMarkedSynthetic: synthetic)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
             .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            return InputEvent(.mouse, isMarkedSynthetic: synthetic)
        case .mouseMoved:
            return nil      // moving the pointer is not using the Mac against an action: only clicks, drags, scrolls, keys
        
        default:
            return nil
        }
    }
}
