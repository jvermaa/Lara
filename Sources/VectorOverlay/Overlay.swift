import AppKit
import QuartzCore
import VectorCore

/// Look and timing of the overlay. Change through `Overlay.shared.options` before first use (or any time).
public struct OverlayOptions: Sendable {
    /// Highlight pulse shown just before a press, seconds.
    public var highlightDuration: TimeInterval = 0.3
    /// How long a circle stays on screen by default, seconds.
    public var circleHold: TimeInterval = 3
    /// Seconds the HUD stays after a command finishes; 0 keeps it up.
    public var hudLingerAfterFinish: TimeInterval = 6
    /// Keep the overlay out of screenshots / screen recordings (NSWindow.sharingType = .none).
    /// Off by default so the live test can see its own pixels; turn on if OCR/vision capture sees the overlay.
    public var excludeFromCapture = false
    /// Show the HUD at all.
    public var hudEnabled = true
    public var highlightColor = NSColor.systemBlue
    public var circleColor = NSColor.systemRed
    public init() {}
}

/// Transparent, click-through, always-on-top drawing over every display: highlight pulses, circles and a HUD.
///
/// Every method is callable from any thread and returns at once (the drawing is queued onto the main
/// thread), so `willAct(frame:)` never delays the action it announces. Rects are in AX / Quartz global
/// coordinates (top-left origin of the primary display), as found in `Target.frame`.
///
/// The main thread must run a run loop for anything to appear: true in an app (`NSApplication.run`), in a
/// CLI with an `async` top-level `main.swift` (the Swift runtime drains the main queue with CFRunLoopRun),
/// or in a synchronous CLI that calls `OverlayHost.runMain { ... }`.
public final class Overlay: @unchecked Sendable {
    public static let shared = Overlay()

    private let lock = NSLock()
    private var _options = OverlayOptions()
    private var _hud = HUDState()
    private var _activeShapes = 0
    private var _hudVisible = false
    /// Tests turn this off to exercise the API without drawing.
    var drawsOnScreen = true

    init() {}

    public var options: OverlayOptions {
        get { lock.lock(); defer { lock.unlock() }; return _options }
        set { lock.lock(); _options = newValue; lock.unlock(); onMain { r in r.applyOptions(newValue) } }
    }

    /// False when there is no window server (ssh session, headless): every call is then a no-op.
    public var isAvailable: Bool { OverlayHost.hasWindowServer }

    /// Shapes on screen right now (highlights + circles).
    public var activeShapes: Int { lock.lock(); defer { lock.unlock() }; return _activeShapes }
    public var isIdle: Bool { activeShapes == 0 }

    // MARK: Shapes

    /// The executor's hook: called just before a control at `frame` is pressed. Non-blocking.
    public func willAct(frame: CGRect) { highlight(frame: frame) }

    /// Rounded-rect pulse over `frame` (AX coordinates).
    public func highlight(frame: CGRect, duration: TimeInterval? = nil) {
        guard usable(frame) else { return }
        let d = duration ?? options.highlightDuration
        bump(+1)
        onMain { r in r.highlight(axFrame: frame, duration: d) { self.bump(-1) } }
    }

    /// Draws an oval around `frame` (AX coordinates) and holds it for `hold` seconds; `label` is shown under it.
    public func circle(frame: CGRect, label: String? = nil, hold: TimeInterval? = nil) {
        guard usable(frame) else { return }
        let h = hold ?? options.circleHold
        bump(+1)
        onMain { r in r.circle(axFrame: frame, label: label, hold: h) { self.bump(-1) } }
    }

    /// Circle a control from a snapshot by ref; returns false if the ref is unknown or has no frame.
    @discardableResult
    public func circle(ref: Int, in screen: ScreenSnapshot, hold: TimeInterval? = nil) -> Bool {
        guard let t = screen.target(ref: ref), t.frame.width > 0, t.frame.height > 0 else { return false }
        circle(frame: t.frame, label: t.label.isEmpty ? nil : t.label, hold: hold)
        return true
    }

    /// Remove every highlight and circle now.
    public func clearShapes() { onMain { r in r.clearShapes() } }

    /// Suspends until all shapes are gone (or `timeout` passes). A CLI calls this before exiting
    /// so a circle is seen for its full hold time.
    public func waitUntilIdle(timeout: TimeInterval = 10) async {
        let end = Date().addingTimeInterval(timeout)
        while !isIdle && Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    // MARK: HUD

    public var hudState: HUDState { lock.lock(); defer { lock.unlock() }; return _hud }

    /// Start timing a command: the timer counts from `speechEnd`.
    public func hudBegin(speechEnd: Date = Date(), transcript: String? = nil, stage: HUDStage = .transcribing) {
        hudUpdate { s in s = HUDState(stage: stage, speechEnd: speechEnd, transcript: transcript) }
    }
    public func hudSet(stage: HUDStage) { hudUpdate { $0.stage = stage } }
    public func hudSet(transcript: String) { hudUpdate { $0.transcript = transcript } }
    public func hudSet(lastAction: String) { hudUpdate { $0.lastAction = lastAction } }
    public func hudSet(lastAction: Action) { hudSet(lastAction: HUDFormat.actionSummary(lastAction)) }
    public func hudSet(note: String?) { hudUpdate { $0.note = note } }
    /// Copy timer start, transcript, last action and stage from a command timeline.
    public func hudApply(_ t: CommandTimeline) { hudUpdate { $0.apply(t) } }

    /// Freeze the timer and mark the command done/failed; the HUD hides after `options.hudLingerAfterFinish`.
    public func hudFinish(ok: Bool, note: String? = nil) {
        hudUpdate { s in
            s.stage = ok ? .done : .failed
            if s.stoppedAt == nil { s.stoppedAt = Date() }
            if let note { s.note = note }
        }
    }

    /// Finish with the answer shown large: the HUD stays for reading time (at least `hudLingerAfterFinish`) or
    /// until the next `hudShow`/`hudBegin` (the next key press). `note` replaces the small note line (nil clears it).
    public func hudFinish(ok: Bool, reply: String?, note: String?) {
        hudUpdate { s in
            s.stage = ok ? .done : .failed
            if s.stoppedAt == nil { s.stoppedAt = Date() }
            s.note = note
            s.reply = reply
        }
    }

    /// Show the HUD with a stage and no timer (e.g. "listening", "paused").
    public func hudShow(stage: HUDStage, note: String? = nil) {
        hudUpdate { s in s = HUDState(stage: stage, note: note) }
    }

    public func hudHide() {
        lock.lock(); _hudVisible = false; lock.unlock()
        onMain { r in r.hideHUD() }
    }

    /// Change the HUD state with a closure and redraw.
    public func hudUpdate(_ change: (inout HUDState) -> Void) {
        guard options.hudEnabled, isAvailable else { return }
        lock.lock(); change(&_hud); let s = _hud; _hudVisible = true; lock.unlock()
        let base = options.hudLingerAfterFinish
        let linger = base > 0 ? HUDFormat.linger(reply: s.reply, minimum: base) : 0
        onMain { r in r.showHUD(s, linger: linger) }
    }

    // MARK: Plumbing

    private func usable(_ f: CGRect) -> Bool {
        isAvailable && drawsOnScreen && !f.isNull && !f.isInfinite && f.width >= 0 && f.height >= 0 && (f.width > 0 || f.height > 0)
    }

    private func bump(_ d: Int) { lock.lock(); _activeShapes = max(0, _activeShapes + d); lock.unlock() }

    private func onMain(_ work: @escaping @MainActor (OverlayRenderer) -> Void) {
        guard isAvailable, drawsOnScreen else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { work(OverlayRenderer.shared) }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { work(OverlayRenderer.shared) } }
        }
    }
}

/// Process setup so overlays work outside an app bundle (the `vector` CLI, tests).
public enum OverlayHost {
    /// True when this process can talk to the window server (a logged-in GUI session).
    public static let hasWindowServer: Bool = {
        if ProcessInfo.processInfo.environment["VECTOR_NO_OVERLAY"] == "1" { return false }
        return CGSessionCopyCurrentDictionary() != nil
    }()

    /// Connect to the window server and become an accessory app (no Dock icon, no menu bar, never
    /// steals focus). Idempotent; safe from any thread (runs on the main thread). Called on first use anyway.
    public static func prepare() {
        guard hasWindowServer else { return }
        let work: @MainActor () -> Void = {
            let app = NSApplication.shared
            let inBundle = Bundle.main.bundleURL.pathExtension == "app"
            if !inBundle && app.activationPolicy() != .accessory { app.setActivationPolicy(.accessory) }
        }
        if Thread.isMainThread { MainActor.assumeIsolated(work) }
        else { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
    }

    /// For a CLI whose main thread would otherwise block: runs `body` off the main thread while the main
    /// thread runs AppKit, waits for overlays to finish (at most `drainTimeout` s), then exits with `body`'s code.
    /// Call from the main thread of `main.swift`; never returns.
    public static func runMain(drainTimeout: TimeInterval = 5, _ body: @escaping @Sendable () async -> Int32) -> Never {
        precondition(Thread.isMainThread, "OverlayHost.runMain must be called on the main thread")
        guard hasWindowServer else {
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var code: Int32 = 0
            Task.detached { code = await body(); sem.signal() }
            sem.wait()
            exit(code)
        }
        prepare()
        Task.detached {
            let code = await body()
            await Overlay.shared.waitUntilIdle(timeout: drainTimeout)
            exit(code)
        }
        MainActor.assumeIsolated { NSApplication.shared.run() }
        exit(0)
    }
}

// MARK: - Main-thread renderer

@MainActor
final class OverlayRenderer {
    private static var instance: OverlayRenderer?
    static var shared: OverlayRenderer {
        if let i = instance { return i }
        OverlayHost.prepare()
        let r = OverlayRenderer(owner: Overlay.shared)
        instance = r
        return r
    }

    private let owner: Overlay
    private var panels: [(screen: CGRect, panel: OverlayPanel)] = []
    private var primaryHeight: CGFloat = 0
    private var liveShapes = 0
    private var hudPanel: OverlayPanel?
    private var hudBox: CALayer?
    private var hudText: CATextLayer?
    private var hudReply: CATextLayer?
    private var hudTimer: DispatchSourceTimer?
    private var hudHideWork: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?

    private init(owner: Overlay) {
        self.owner = owner
        rebuildPanels()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildPanels() }
        }
    }

    func applyOptions(_ o: OverlayOptions) {
        for p in panels { p.panel.sharingType = o.excludeFromCapture ? .none : .readOnly }
        hudPanel?.sharingType = o.excludeFromCapture ? .none : .readOnly
    }

    private func rebuildPanels() {
        for p in panels { p.panel.orderOut(nil) }
        panels = NSScreen.screens.map { s in (s.frame, OverlayPanel(frame: s.frame)) }
        primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        applyOptions(owner.options)
        if liveShapes > 0 { panels.forEach { $0.panel.orderFrontRegardless() } }
    }

    /// Panels (and the local rect in each) that a global AX rect touches.
    private func placements(axFrame: CGRect, grow: (CGRect) -> CGRect) -> [(OverlayPanel, CGRect)] {
        let ak = grow(OverlayGeometry.appKitRect(fromAX: axFrame, primaryHeight: primaryHeight))
        let idx = OverlayGeometry.screens(touching: ak, screens: panels.map(\.screen))
        return idx.map { i in (panels[i].panel, OverlayGeometry.localRect(ak, inScreen: panels[i].screen)) }
    }

    private func shapeBegan() {
        liveShapes += 1
        if liveShapes == 1 { panels.forEach { $0.panel.orderFrontRegardless() } }
    }

    private func shapeEnded() {
        liveShapes = max(0, liveShapes - 1)
        // Off screen when idle, so the full-screen windows never sit over anything for hit tests.
        if liveShapes == 0 { panels.forEach { $0.panel.orderOut(nil) } }
    }

    func highlight(axFrame: CGRect, duration: TimeInterval, done: @escaping () -> Void) {
        let places = placements(axFrame: axFrame) { OverlayGeometry.highlightRect(around: $0) }
        guard !places.isEmpty else { done(); return }
        shapeBegan()
        let color = owner.options.highlightColor
        var layers: [CALayer] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (panel, r) in places {
            let l = CAShapeLayer()
            l.frame = r
            let radius = min(8, r.height / 4)
            l.path = CGPath(roundedRect: CGRect(origin: .zero, size: r.size), cornerWidth: radius, cornerHeight: radius, transform: nil)
            l.fillColor = color.withAlphaComponent(0.18).cgColor
            l.strokeColor = color.cgColor
            l.lineWidth = 3
            l.opacity = 0
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]; fade.keyTimes = [0, 0.15, 0.65, 1]
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1.18; grow.toValue = 1.0
            grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
            let g = CAAnimationGroup()
            g.animations = [fade, grow]; g.duration = duration
            g.fillMode = .forwards; g.isRemovedOnCompletion = false
            l.add(g, forKey: "pulse")
            panel.canvas.addSublayer(l)
            layers.append(l)
        }
        CATransaction.commit()
        CATransaction.flush()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { [weak self] in
            MainActor.assumeIsolated {
                layers.forEach { $0.removeFromSuperlayer() }
                CATransaction.flush()
                self?.shapeEnded()
                done()
            }
        }
    }

    func circle(axFrame: CGRect, label: String?, hold: TimeInterval, done: @escaping () -> Void) {
        let places = placements(axFrame: axFrame) { OverlayGeometry.circleRect(around: $0) }
        guard !places.isEmpty else { done(); return }
        shapeBegan()
        let color = owner.options.circleColor
        var layers: [CALayer] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, (panel, r)) in places.enumerated() {
            let l = CAShapeLayer()
            l.frame = r
            l.path = CGPath(ellipseIn: CGRect(origin: .zero, size: r.size).insetBy(dx: 2, dy: 2), transform: nil)
            l.fillColor = NSColor.clear.cgColor
            l.strokeColor = color.cgColor
            l.lineWidth = 4
            l.lineCap = .round
            l.shadowColor = NSColor.black.cgColor; l.shadowOpacity = 0.35; l.shadowRadius = 3; l.shadowOffset = .zero
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0; draw.toValue = 1; draw.duration = 0.35
            draw.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            l.add(draw, forKey: "draw")
            panel.canvas.addSublayer(l)
            layers.append(l)
            if i == 0, let label, !label.isEmpty {
                let t = Self.labelLayer(HUDFormat.truncate(label, max: 40), color: color)
                t.frame.origin = CGPoint(x: r.midX - t.frame.width / 2, y: r.minY - t.frame.height - 4)
                panel.canvas.addSublayer(t)
                layers.append(t)
            }
        }
        CATransaction.commit()
        CATransaction.flush()
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.4, hold)) {
            MainActor.assumeIsolated {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.25)
                layers.forEach { $0.opacity = 0 }
                CATransaction.commit()
                CATransaction.flush()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.4, hold) + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                layers.forEach { $0.removeFromSuperlayer() }
                CATransaction.flush()
                self?.shapeEnded()
                done()
            }
        }
    }

    func clearShapes() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for p in panels { p.panel.canvas.sublayers?.forEach { $0.removeFromSuperlayer() } }
        CATransaction.commit(); CATransaction.flush()
    }

    private static func labelLayer(_ text: String, color: NSColor) -> CATextLayer {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let size = (text as NSString).size(withAttributes: [.font: font])
        let t = CATextLayer()
        t.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        t.alignmentMode = .center
        t.backgroundColor = color.withAlphaComponent(0.9).cgColor
        t.cornerRadius = 5
        t.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        t.frame = CGRect(x: 0, y: 0, width: ceil(size.width) + 14, height: ceil(size.height) + 4)
        return t
    }

    // MARK: HUD

    func showHUD(_ s: HUDState, linger: TimeInterval) {
        ensureHUD()
        renderHUD(s)
        hudPanel?.orderFrontRegardless()
        hudHideWork?.cancel(); hudHideWork = nil
        if s.isTiming { startHUDTimer() } else { stopHUDTimer() }
        if s.stage.isFinal || s.stoppedAt != nil, linger > 0 {
            let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.hideHUD() } }
            hudHideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: w)
        }
    }

    func hideHUD() {
        stopHUDTimer()
        hudHideWork?.cancel(); hudHideWork = nil
        hudPanel?.orderOut(nil)
    }

    private func startHUDTimer() {
        guard hudTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let s = self.owner.hudState
                self.renderHUD(s)
                if !s.isTiming { self.stopHUDTimer() }
            }
        }
        hudTimer = t
        t.resume()
    }

    private func stopHUDTimer() { hudTimer?.cancel(); hudTimer = nil }

    private static let hudWidth: CGFloat = 340
    private static let hudReplyWidth: CGFloat = 460
    private static let hudReplyFont = NSFont.systemFont(ofSize: 17, weight: .medium)
    private static let hudWorkingFont = NSFont.systemFont(ofSize: 15, weight: .regular)
    private static let hudFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let hudHeadFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private static let lineHeight: CGFloat = 17

    private func ensureHUD() {
        guard hudPanel == nil else { return }
        let p = OverlayPanel(frame: CGRect(x: 0, y: 0, width: Self.hudWidth, height: 60))
        let box = CALayer()
        box.backgroundColor = NSColor(white: 0.08, alpha: 0.82).cgColor
        box.cornerRadius = 10
        box.borderColor = NSColor(white: 1, alpha: 0.15).cgColor
        box.borderWidth = 1
        let text = CATextLayer()
        text.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        text.isWrapped = false
        text.truncationMode = .end
        box.addSublayer(text)
        let reply = CATextLayer()
        reply.contentsScale = text.contentsScale
        reply.isWrapped = true
        reply.truncationMode = .end
        box.addSublayer(reply)
        p.canvas.addSublayer(box)
        p.sharingType = owner.options.excludeFromCapture ? .none : .readOnly
        hudPanel = p; hudBox = box; hudText = text; hudReply = reply
    }

    private func renderHUD(_ s: HUDState) {
        guard let p = hudPanel, let box = hudBox, let text = hudText else { return }
        let lines = HUDFormat.lines(s)
        let str = NSMutableAttributedString()
        for (i, line) in lines.enumerated() {
            let color: NSColor = i == 0 ? (s.stage == .failed ? .systemRed : s.stage == .done ? .systemGreen : .white)
                                        : NSColor(white: 0.85, alpha: 1)
            str.append(NSAttributedString(string: (i > 0 ? "\n" : "") + line,
                                          attributes: [.font: i == 0 ? Self.hudHeadFont : Self.hudFont, .foregroundColor: color]))
        }
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vis = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        // The reply area: the answer in a large, wrapped font (or a dim "working…" while a command runs).
        let replyText = HUDFormat.replyText(s)
        let width = replyText != nil && s.reply != nil ? Self.hudReplyWidth : Self.hudWidth
        var replyStr: NSAttributedString?
        var replyH: CGFloat = 0
        if let r = replyText {
            let working = s.reply == nil
            let color: NSColor = working ? NSColor(white: 0.75, alpha: 1) : .white
            let a = NSAttributedString(string: r, attributes: [.font: working ? Self.hudWorkingFont : Self.hudReplyFont,
                                                               .foregroundColor: color])
            let maxH = min(vis.height * 0.6, 420)
            let fit = a.boundingRect(with: CGSize(width: width - 24, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading])
            replyH = min(maxH, ceil(fit.height) + 2)
            replyStr = a
        }
        let linesH = CGFloat(lines.count) * Self.lineHeight
        let gap: CGFloat = replyStr == nil ? 0 : 8
        let h = linesH + gap + replyH + 16
        let size = CGSize(width: width, height: h)
        let origin = OverlayGeometry.hudOrigin(size: size, visibleFrame: vis)
        if p.frame.size != size || p.frame.origin != origin { p.setFrame(CGRect(origin: origin, size: size), display: false) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        box.frame = CGRect(origin: .zero, size: size)
        // Layer coordinates have their origin at the bottom: the lines sit on top, the reply under them.
        text.frame = CGRect(x: 12, y: h - 8 - linesH, width: size.width - 24, height: linesH)
        text.string = str
        if let reply = hudReply {
            reply.frame = CGRect(x: 12, y: 8, width: size.width - 24, height: replyH)
            reply.string = replyStr
            reply.isHidden = replyStr == nil
        }
        CATransaction.commit(); CATransaction.flush()
    }
}

/// Borderless, transparent, click-through panel that never takes focus.
final class OverlayPanel: NSPanel {
    let canvas: CALayer

    init(frame: CGRect) {
        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: frame.size)
        view.layer = root          // layer-hosting: layer first, then wantsLayer
        view.wantsLayer = true
        canvas = root
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        animationBehavior = .none
        contentView = view
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
