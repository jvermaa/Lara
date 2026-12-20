import AVFoundation
import CoreGraphics
import Foundation
import VectorCore

// MARK: - Hotkey

/// A push-to-talk key. Modifier keys (Option, Command, ...) are tracked through their device-specific
/// flag bit so right Option and left Option are told apart; ordinary keys (F13...) through key down/up.
public struct Hotkey: Equatable, Sendable, CustomStringConvertible {
    public var name: String
    public var keyCode: UInt16
    /// Device-dependent modifier bit (NX_DEVICE*KEYMASK) for modifier keys; nil for ordinary keys.
    public var deviceFlag: UInt64?

    public init(name: String, keyCode: UInt16, deviceFlag: UInt64? = nil) {
        self.name = name; self.keyCode = keyCode; self.deviceFlag = deviceFlag
    }
    public var isModifier: Bool { deviceFlag != nil }
    public var description: String { name }

    public static let rightOption = Hotkey(name: "right_option", keyCode: 61, deviceFlag: 0x40)
    public static let leftOption = Hotkey(name: "left_option", keyCode: 58, deviceFlag: 0x20)
    public static let rightCommand = Hotkey(name: "right_command", keyCode: 54, deviceFlag: 0x10)
    public static let rightControl = Hotkey(name: "right_control", keyCode: 62, deviceFlag: 0x2000)
    public static let rightShift = Hotkey(name: "right_shift", keyCode: 60, deviceFlag: 0x04)
    public static let fn = Hotkey(name: "fn", keyCode: 63, deviceFlag: 0x800000)
    public static let f13 = Hotkey(name: "f13", keyCode: 105)
    public static let f14 = Hotkey(name: "f14", keyCode: 107)
    public static let f15 = Hotkey(name: "f15", keyCode: 113)
    public static let f16 = Hotkey(name: "f16", keyCode: 106)
    public static let f17 = Hotkey(name: "f17", keyCode: 64)
    public static let f18 = Hotkey(name: "f18", keyCode: 79)
    public static let f19 = Hotkey(name: "f19", keyCode: 80)

    public static let all: [Hotkey] = [rightOption, leftOption, rightCommand, rightControl, rightShift, fn,
                                       f13, f14, f15, f16, f17, f18, f19]

    /// "right_option", "Right Option", "rightoption", "f13", or "keycode:105".
    public static func named(_ s: String) -> Hotkey? {
        let k = s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == ":" }
        if k.hasPrefix("keycode:"), let code = UInt16(k.dropFirst(8)) { return Hotkey(name: k, keyCode: code) }
        let alias = ["ralt": "rightoption", "roption": "rightoption", "rcmd": "rightcommand", "rctrl": "rightcontrol"]
        let key = alias[k] ?? k
        return all.first { $0.name.replacingOccurrences(of: "_", with: "") == key }
    }

    /// VECTOR_PTT_KEY, default right Option.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Hotkey {
        env["VECTOR_PTT_KEY"].flatMap(named) ?? .rightOption
    }
}

// MARK: - State machine (pure; unit-tested)

/// Hold-to-talk logic. Feed it key events with timestamps; it says when a recording begins, ends or
/// must be thrown away. A tap shorter than `minHold` is ignored (accidental press); another key pressed
/// while holding means the key is being used as a modifier (Option+letter), so the recording is cancelled;
/// holding past `maxHold` ends the recording.
public struct PushToTalkStateMachine: Sendable {
    public enum Input: Equatable, Sendable {
        case keyDown(UInt16, isRepeat: Bool)
        case keyUp(UInt16)
        case flagsChanged(UInt16, flags: UInt64)
        case tick                                  // timer: checks maxHold
    }
    public enum Output: Equatable, Sendable {
        case began
        case ended(duration: Double)
        case cancelled(String)
    }
    public enum State: Equatable, Sendable { case idle, holding(since: Double), ignoringUntilRelease }

    public var hotkey: Hotkey
    public var minHold: Double
    public var maxHold: Double
    public private(set) var state: State = .idle

    public init(hotkey: Hotkey = .rightOption, minHold: Double = 0.15, maxHold: Double = 30) {
        self.hotkey = hotkey; self.minHold = minHold; self.maxHold = maxHold
    }

    public mutating func handle(_ input: Input, at t: Double) -> Output? {
        switch input {
        case .flagsChanged(let code, let flags):
            guard hotkey.isModifier, code == hotkey.keyCode, let bit = hotkey.deviceFlag else {
                // Another modifier changed while holding: harmless (e.g. resting a hand on Shift). Ignore.
                return nil
            }
            return (flags & bit) != 0 ? press(at: t) : release(at: t)
        case .keyDown(let code, let isRepeat):
            if !hotkey.isModifier && code == hotkey.keyCode {
                return isRepeat ? nil : press(at: t)
            }
            if case .holding = state {
                state = .ignoringUntilRelease
                return .cancelled("chord")
            }
            return nil
        case .keyUp(let code):
            if !hotkey.isModifier && code == hotkey.keyCode { return release(at: t) }
            return nil
        case .tick:
            if case .holding(let since) = state, t - since >= maxHold {
                state = .ignoringUntilRelease
                return .ended(duration: t - since)
            }
            return nil
        }
    }

    private mutating func press(at t: Double) -> Output? {
        guard state == .idle else { return nil }
        state = .holding(since: t)
        return .began
    }

    private mutating func release(at t: Double) -> Output? {
        switch state {
        case .holding(let since):
            state = .idle
            let d = t - since
            return d < minHold ? .cancelled("tap") : .ended(duration: d)
        case .ignoringUntilRelease:
            state = .idle
            return nil
        case .idle:
            return nil
        }
    }
}

// MARK: - Audio capture

/// Something that records while the key is held. The real one is `MicCapture`; tests use a fake.
public protocol AudioCapture: AnyObject {
    func begin() throws
    /// Stop and return 16 kHz mono samples.
    func end() -> [Float]
    func cancel()
}

/// Microphone capture with AVAudioEngine, converted to 16 kHz mono as buffers arrive.
///
/// The engine, its input tap and the converter are set up once (`prewarm()`, called by `HotkeyPushToTalk.start`)
/// and the engine is left prepared but stopped, so a key press only calls `engine.start()`. The microphone
/// itself (and the orange indicator) runs only between `begin()` and `end()`.
public final class MicCapture: AudioCapture, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var resampler: StreamingResampler?
    private var tapFormat: AVAudioFormat?
    private var armed = false
    private var beginHostTime: UInt64 = 0
    /// false = the old path (tap, converter and prepare on every press), kept to measure the difference.
    public let keepReady: Bool
    /// Time spent inside `begin()` (setup + engine start) on the last press.
    public private(set) var engineStartSeconds: Double?
    /// begin() -> host time of the first captured sample, and -> arrival of the first buffer, on the last press.
    public private(set) var firstSampleSeconds: Double?
    public private(set) var firstBufferArrivalSeconds: Double?

    public init(keepReady: Bool = true) { self.keepReady = keepReady }

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Shows the system prompt if the user has not decided yet. Never called from tests.
    public static func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Build the input node, tap and converter and prepare the engine without starting the microphone.
    public func prewarm() throws {
        guard Self.permission == .authorized else {
            throw VectorError.permission("Microphone (System Settings > Privacy & Security > Microphone)")
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        if let f = tapFormat, f == format { return }      // already set up for this device format
        let r = try StreamingResampler(inputFormat: format)
        input.removeTap(onBus: 0)
        lock.lock(); resampler = r; tapFormat = format; lock.unlock()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, when in
            self?.receive(buffer, when)
        }
        engine.prepare()
    }

    private func receive(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        let arrival = mach_absolute_time()
        lock.lock(); defer { lock.unlock() }
        guard armed, let r = resampler else { return }
        if firstSampleSeconds == nil {
            firstBufferArrivalSeconds = Self.seconds(from: beginHostTime, to: arrival)
            if when.isHostTimeValid { firstSampleSeconds = Self.seconds(from: beginHostTime, to: when.hostTime) }
        }
        samples += (try? r.append(buffer)) ?? []
    }

    private static func seconds(from a: UInt64, to b: UInt64) -> Double {
        b >= a ? AVAudioTime.seconds(forHostTime: b - a) : -AVAudioTime.seconds(forHostTime: a - b)
    }

    public func begin() throws {
        let t0 = mach_absolute_time()
        try prewarm()
        lock.lock()
        samples.removeAll(keepingCapacity: true); samples.reserveCapacity(16_000 * 10)
        firstSampleSeconds = nil; firstBufferArrivalSeconds = nil
        beginHostTime = t0; armed = true
        lock.unlock()
        do { try engine.start() } catch { lock.lock(); armed = false; lock.unlock(); throw error }
        engineStartSeconds = Self.seconds(from: t0, to: mach_absolute_time())
    }

    public func end() -> [Float] {
        engine.stop()
        lock.lock()
        armed = false
        if let r = resampler { samples += (try? r.finish()) ?? [] }
        let out = samples
        samples = []
        lock.unlock()
        if keepReady {
            engine.prepare()                       // ready for the next press; the mic stays off
        } else {
            engine.inputNode.removeTap(onBus: 0)
            lock.lock(); resampler = nil; tapFormat = nil; lock.unlock()
        }
        return out
    }

    public func cancel() { _ = end() }
}

// MARK: - Push-to-talk

/// One finished push-to-talk recording.
public struct Utterance: Sendable {
    public var samples: [Float]          // 16 kHz mono
    public var speechStart: Date
    public var speechEnd: Date           // key release: CommandTimeline.speechEnd
    public var seconds: Double { Double(samples.count) / AudioConversion.targetSampleRate }
}

/// Global hold-to-talk hotkey (default right Option; VECTOR_PTT_KEY to change) that records the mic while held.
///
/// Uses a listen-only CGEvent tap on the main run loop, so the host must run the main run loop (an NSApplication
/// or `RunLoop.main.run()`). The tap needs Accessibility or Input Monitoring for the host app; the recording
/// needs Microphone. `onSpeechEnd` runs on the main thread right after release; `lastSpeechEnd` holds the
/// release time (use it as CommandTimeline.speechEnd), or use `onUtterance` to get it with the samples.
public final class HotkeyPushToTalk: PushToTalk, @unchecked Sendable {
    public let capture: AudioCapture
    public private(set) var machine: PushToTalkStateMachine
    public private(set) var lastSpeechStart: Date?
    public private(set) var lastSpeechEnd: Date?
    /// Called with the samples and timestamps (after `onSpeechEnd`).
    public var onUtterance: ((Utterance) -> Void)?
    /// Called when a press is discarded (tap too short, chord, mic error).
    public var onCancel: ((String) -> Void)?

    private var onSpeechStart: (() -> Void)?
    private var onSpeechEnd: (([Float]) -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var maxTimer: DispatchWorkItem?
    private var recording = false

    public init(hotkey: Hotkey = .fromEnvironment(), capture: AudioCapture = MicCapture(),
                minHold: Double = 0.15, maxHold: Double = 30) {
        self.capture = capture
        self.machine = PushToTalkStateMachine(hotkey: hotkey, minHold: minHold, maxHold: maxHold)
    }

    public var hotkey: Hotkey { machine.hotkey }

    public func start(onSpeechStart: @escaping () -> Void, onSpeechEnd: @escaping ([Float]) -> Void) throws {
        self.onSpeechStart = onSpeechStart
        self.onSpeechEnd = onSpeechEnd
        guard tap == nil else { return }
        if let mic = capture as? MicCapture, mic.keepReady { try? mic.prewarm() }   // a press then only starts the engine
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: CGEventMask(mask), callback: hotkeyTapCallback,
                                           userInfo: me) else {
            throw VectorError.permission("Input Monitoring or Accessibility for the global push-to-talk hotkey")
        }
        tap = port
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    public func stop() {
        if let port = tap { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        if let src = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil; source = nil
        maxTimer?.cancel()
        if recording { capture.cancel(); recording = false }
        machine = PushToTalkStateMachine(hotkey: machine.hotkey, minHold: machine.minHold, maxHold: machine.maxHold)
    }

    /// Wire callbacks without installing the event tap (offline tests feed `handle` directly).
    func setCallbacksForTesting(onSpeechStart: @escaping () -> Void, onSpeechEnd: @escaping ([Float]) -> Void) {
        self.onSpeechStart = onSpeechStart
        self.onSpeechEnd = onSpeechEnd
    }

    fileprivate func reenableTap() { if let port = tap { CGEvent.tapEnable(tap: port, enable: true) } }

    /// Feed one key event (the event tap calls this; tests call it directly with synthetic events).
    public func handle(_ input: PushToTalkStateMachine.Input, at date: Date = Date()) {
        guard let out = machine.handle(input, at: date.timeIntervalSinceReferenceDate) else { return }
        switch out {
        case .began:
            lastSpeechStart = date
            do {
                try capture.begin()
                recording = true
                onSpeechStart?()
                let item = DispatchWorkItem { [weak self] in self?.handle(.tick) }
                maxTimer = item
                DispatchQueue.main.asyncAfter(deadline: .now() + machine.maxHold, execute: item)
            } catch {
                machine = PushToTalkStateMachine(hotkey: machine.hotkey, minHold: machine.minHold, maxHold: machine.maxHold)
                onCancel?("\(error)")
            }
        case .ended:
            maxTimer?.cancel()
            guard recording else { return }
            recording = false
            lastSpeechEnd = date
            let samples = capture.end()
            onSpeechEnd?(samples)
            onUtterance?(Utterance(samples: samples, speechStart: lastSpeechStart ?? date, speechEnd: date))
        case .cancelled(let why):
            maxTimer?.cancel()
            if recording { capture.cancel(); recording = false }
            onCancel?(why)
        }
    }
}

private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                               userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let ptt = Unmanaged<HotkeyPushToTalk>.fromOpaque(userInfo).takeUnretainedValue()
    let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        ptt.reenableTap()
    case .flagsChanged:
        ptt.handle(.flagsChanged(code, flags: event.flags.rawValue))
    case .keyDown:
        ptt.handle(.keyDown(code, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0))
    case .keyUp:
        ptt.handle(.keyUp(code))
    default:
        break
    }
    return Unmanaged.passUnretained(event)
}
