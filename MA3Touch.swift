// MA3Touch — touchscreen bridge for grandMA3 onPC on macOS 27 touch Macs.
//
// Why: macOS 27 only delivers screen touches to apps linked against the macOS 27 SDK, and only
// through AppKit gesture recognizers. grandMA3 onPC is linked against an older SDK, so it gets nothing.
//
// How: a transparent, non-activating panel sits over each grandMA3 window and catches touches with
// gesture recognizers, then replays them into grandMA3 as mouse / scroll events:
//   1 finger  press/drag/lift -> left mouse down / dragged / up   (taps, faders, swipeys, encoders)
//   2 fingers pan             -> continuous scroll wheel          (sheets, lists)
//   pinch                     -> scroll wheel (zoom in 3D/layout)
// While a finger is on the TRACKPAD (read via MultitouchSupport) the overlay turns click-through, so the
// trackpad keeps working normally.
//
// Needs: Accessibility permission (System Settings > Privacy & Security > Accessibility) to post events.

import AppKit
import ApplicationServices
import ServiceManagement

// MARK: - Logging

let logURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/MA3Touch.log")
let logHandle: FileHandle? = {
    let prev = logURL.deletingLastPathComponent().appendingPathComponent("MA3Touch.prev.log")
    try? FileManager.default.removeItem(at: prev)
    try? FileManager.default.moveItem(at: logURL, to: prev)
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    return try? FileHandle(forWritingTo: logURL)
}()
let t0 = Date()
var verbose = UserDefaults.standard.object(forKey: "verbose") as? Bool ?? false
func log(_ s: String) {
    logHandle?.write((String(format: "%8.3f ", Date().timeIntervalSince(t0)) + s + "\n").data(using: .utf8)!)
}

// MARK: - Settings

enum Injection: String { case direct, system }
struct Settings {
    static var d = UserDefaults.standard
    static var enabled: Bool { get { d.object(forKey: "enabled") as? Bool ?? true } set { d.set(newValue, forKey: "enabled") } }
    /// grandMA3 ignores events posted straight to its process, so delivery is always system-wide.
    static var injection: Injection { get { .system } set { d.set(newValue.rawValue, forKey: "injection") } }
    static var invertScroll: Bool { get { d.bool(forKey: "invertScroll") } set { d.set(newValue, forKey: "invertScroll") } }
    static var invertZoom: Bool { get { d.bool(forKey: "invertZoom") } set { d.set(newValue, forKey: "invertZoom") } }
    static var scrollGain: Double { get { d.object(forKey: "scrollGain") as? Double ?? 1.0 } set { d.set(newValue, forKey: "scrollGain") } }
    static var pinchGain: Double { get { d.object(forKey: "pinchGain") as? Double ?? 1.0 } set { d.set(newValue, forKey: "pinchGain") } }
    static var showTint: Bool { get { d.bool(forKey: "showTint") } set { d.set(newValue, forKey: "showTint") } }
    /// ms to wait before pressing, so a 2-finger gesture doesn't start with a stray click
    static var pressDelayMs: Double { get { d.object(forKey: "pressDelayMs") as? Double ?? 45 } set { d.set(newValue, forKey: "pressDelayMs") } }
    /// Experimental: instead of the overlay turning click-through during a gesture, punch a transparent hole under the pointer.
    static var holeMode: Bool { get { d.bool(forKey: "holeMode") } set { d.set(newValue, forKey: "holeMode") } }
    /// Console-style scroll: 2 fingers = hold left+right mouse buttons and move (MA3's documented mouse equivalent),
    /// 3+ fingers = the same with Option held. Off = send mouse-wheel steps instead.
    static var buttonScroll: Bool { get { d.object(forKey: "buttonScroll") as? Bool ?? true } set { d.set(newValue, forKey: "buttonScroll") } }
    /// Default on: keep the overlay solid while a finger is held (click-through only for the instant of the press),
    /// so a second finger tapping during the hold is seen -> console-style "hold + tap" edit.
    static var holdTapEdit: Bool { get { d.object(forKey: "holdTapEdit") as? Bool ?? true } set { d.set(newValue, forKey: "holdTapEdit") } }
    /// Turn macOS's own touch gestures off while the bridge is on (they swallow 3- and 4-finger touches), restore on quit.
    static var manageGestures: Bool { get { d.object(forKey: "manageGestures") as? Bool ?? true } set { d.set(newValue, forKey: "manageGestures") } }
    static var showTouches: Bool { get { d.bool(forKey: "showTouches") } set { d.set(newValue, forKey: "showTouches") } }
    /// Touch calibration (CG global coords): true = a * reported + b, per axis
    static var cal: [Double] { get { d.array(forKey: "cal") as? [Double] ?? [1, 0, 1, 0] } set { d.set(newValue, forKey: "cal") } }
}

enum Calibration {
    static func apply(_ p: CGPoint) -> CGPoint {
        let c = Settings.cal
        return CGPoint(x: c[0] * p.x + c[1], y: c[2] * p.y + c[3])
    }
    /// Least-squares fit of target = a * reported + b for one axis; falls back to a pure offset if the slope looks wrong.
    static func fit(_ reported: [Double], _ target: [Double]) -> (Double, Double) {
        let n = Double(reported.count)
        let mr = reported.reduce(0, +) / n, mt = target.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for i in reported.indices { num += (reported[i] - mr) * (target[i] - mt); den += (reported[i] - mr) * (reported[i] - mr) }
        var a = den > 0 ? num / den : 1
        if a < 0.9 || a > 1.1 { a = 1 }
        return (a, mt - a * mr)
    }
}

// MARK: - macOS touch gestures (System Settings > Touch)
//
// macOS keeps 3- and 4-finger touches for its own gestures (Mission Control, App Exposé, Spaces, …) and cancels
// them before an app sees them. While the bridge is on we switch those gestures off, and put every one back
// exactly as the user had it when the bridge is switched off or quits. The user's original values are saved in
// our own preferences first, so if we ever crash they are restored on the next launch.

enum GestureGuard {
    static let domain = "com.apple.SystemGestures"
    static let keys = ["appExpose", "missionControl", "notificationCenter", "showApplications", "showDesktop", "spaceSwap"]
    static let swipeKey = "AppleEnableTouchSwipeNavigate"
    static let savedKey = "savedGestures"
    static let unset = "__unset__"
    private(set) static var active = false

    private static func readSwipe() -> Any? {
        CFPreferencesCopyValue(swipeKey as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    private static func writeSwipe(_ v: Any?) {
        CFPreferencesSetValue(swipeKey as CFString, v as CFPropertyList?, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        DistributedNotificationCenter.default().postNotificationName(NSNotification.Name("AppleEnableTouchSwipeNavigateDidChangeNotification"), object: nil, userInfo: nil, deliverImmediately: true)
    }

    /// Save the user's settings (once) and switch every touch gesture off.
    static func disable() {
        guard !active, let sys = UserDefaults(suiteName: domain) else { return }
        let own = UserDefaults.standard
        if own.dictionary(forKey: savedKey) == nil {          // an existing save = we didn't restore last time; keep it
            var saved: [String: Any] = [:]
            for k in keys { saved[k] = sys.object(forKey: k) ?? unset }
            saved[swipeKey] = readSwipe() ?? unset
            own.set(saved, forKey: savedKey)
            log("touch gestures: saved user settings \(saved)")
        } else {
            log("touch gestures: found settings saved by a previous run that did not restore them; keeping those as the originals")
        }
        for k in keys { sys.set(false, forKey: k) }
        sys.synchronize()
        writeSwipe(false)
        active = true
        log("touch gestures: switched off while MA3 Touch is on")
    }

    /// Put every gesture back exactly as the user had it.
    static func restore() {
        let own = UserDefaults.standard
        guard let saved = own.dictionary(forKey: savedKey), let sys = UserDefaults(suiteName: domain) else { active = false; return }
        for k in keys {
            if let v = saved[k], (v as? String) != unset { sys.set(v, forKey: k) } else { sys.removeObject(forKey: k) }
        }
        sys.synchronize()
        if let v = saved[swipeKey], (v as? String) != unset { writeSwipe(v) } else { writeSwipe(nil) }
        own.removeObject(forKey: savedKey); own.synchronize()
        active = false
        log("touch gestures: restored user settings \(saved)")
    }

    /// Gestures are only switched off while grandMA3 is the app in front, so they keep working everywhere else.
    static func sync() {
        if Settings.manageGestures && Settings.enabled && (Bridge.shared?.ma3Front ?? false) { disable() } else if active || UserDefaults.standard.dictionary(forKey: savedKey) != nil { restore() }
    }
}

// MARK: - Coordinates

/// AppKit global (bottom-left origin) -> CoreGraphics global (top-left origin of the primary display)
func cgPoint(fromAppKit p: NSPoint) -> CGPoint {
    let primaryH = NSScreen.screens.first?.frame.height ?? 0
    return CGPoint(x: p.x, y: primaryH - p.y)
}
func appKitRect(fromCG r: CGRect) -> NSRect {
    let primaryH = NSScreen.screens.first?.frame.height ?? 0
    return NSRect(x: r.origin.x, y: primaryH - r.origin.y - r.height, width: r.width, height: r.height)
}

// MARK: - Event injection

final class Injector {
    var targetPID: pid_t = 0
    var targetWindowID: CGWindowID = 0
    private let src = CGEventSource(stateID: .hidSystemState)

    private func post(_ e: CGEvent) {
        if Settings.injection == .direct && targetPID != 0 {
            if targetWindowID != 0 {
                e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(targetWindowID))
                e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(targetWindowID))
            }
            e.postToPid(targetPID)
        } else {
            e.post(tap: .cghidEventTap)
        }
    }

    /// grandMA3's mouse equivalent of a two-finger scroll: hold LEFT and RIGHT buttons and move.
    /// With `option` it is the three-or-more-finger scroll (scrolls the user-defined area).
    private var optionHeld = false
    private func both(_ types: [(CGEventType, CGMouseButton)], at p: CGPoint) {
        for (t, b) in types {
            guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: b) else { continue }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            if optionHeld { e.flags.insert(.maskAlternate) }
            post(e)
        }
    }
    private func optionKey(_ down: Bool) {
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: 58, keyDown: down) else { return }
        if down { e.flags.insert(.maskAlternate) }
        e.post(tap: .cghidEventTap)
        optionHeld = down
    }
    func rightButton(_ down: Bool, at p: CGPoint) {
        both([(down ? .rightMouseDown : .rightMouseUp, .right)], at: p)
    }
    func bothDown(at p: CGPoint, option: Bool) {
        if option { optionKey(true) }
        moveTo(p)
        both([(.leftMouseDown, .left), (.rightMouseDown, .right)], at: p)
        if verbose { log("both-buttons down at=\(p) option=\(option)") }
    }
    func bothDrag(to p: CGPoint) { both([(.leftMouseDragged, .left), (.rightMouseDragged, .right)], at: p) }
    func bothUp(at p: CGPoint) {
        both([(.rightMouseUp, .right), (.leftMouseUp, .left)], at: p)
        if optionHeld { optionKey(false) }
        if verbose { log("both-buttons up at=\(p)") }
    }

    /// A real "mouse moved" to p. grandMA3 tracks the pointer from moved events, so every press and wheel
    /// step must be preceded by one, or it lands wherever the pointer was before (a silent warp isn't enough).
    /// Right click = grandMA3 onPC's mouse equivalent of the console's two-finger "edit" tap.
    func rightClick(at p: CGPoint) {
        moveTo(p)
        for t in [CGEventType.rightMouseDown, .rightMouseUp] {
            guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .right) else { continue }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            post(e)
        }
        if verbose { log("right click (edit) at=\(p)") }
    }

    func moveTo(_ p: CGPoint) {
        guard let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return }
        post(e)
    }

    func mouse(_ type: CGEventType, at p: CGPoint) {
        if Settings.injection == .direct { CGWarpMouseCursorPosition(p); CGAssociateMouseAndMouseCursorPosition(1) }
        if type == .leftMouseDown { moveTo(p) }
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        if type == .leftMouseDown || type == .leftMouseDragged { e.setDoubleValueField(.mouseEventPressure, value: 1.0) }
        post(e)
    }

    /// Whole mouse-wheel notches (line units, non-continuous). grandMA3 quantises fractional trackpad-style
    /// deltas like a wheel, which made small zoom-in steps vanish; whole notches behave the same both ways.
    func wheel(dy: Int32, dx: Int32 = 0, at p: CGPoint) {
        guard dy != 0 || dx != 0 else { return }
        moveTo(p)
        guard let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.location = p
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        post(e)
        if verbose { log("wheel dy=\(dy) dx=\(dx) at=\(p)") }
    }
}

// MARK: - Raw touch recognizer
//
// The ONLY gesture recognizer on the overlay. It listens to raw direct touches and nothing else: it never reacts to
// mouse events, so the synthetic clicks we send to grandMA3 can't loop back in and trigger more clicks (the stock
// press/click recognizers did exactly that). Every finger's position is forwarded to TouchView, which runs the
// gesture logic itself.

final class RawTouchRecognizer: NSGestureRecognizer {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [.direct]
        delaysPrimaryMouseButtonEvents = false
    }
    convenience init() { self.init(target: nil, action: nil) }
    required init?(coder: NSCoder) { fatalError() }

    private func forward(_ e: NSEvent) -> Int {
        guard let v = view as? TouchView else { return 0 }
        var cur: [NSObject: NSPoint] = [:]
        for t in e.touches(matching: .touching, in: v) where t.type == .direct {
            if let k = t.identity as? NSObject { cur[k] = t.location(in: v) }
        }
        v.touchesUpdated(cur)
        return cur.count
    }
    override func touchesBegan(with e: NSEvent) { _ = forward(e); if state == .possible { state = .began } }
    override func touchesMoved(with e: NSEvent) { _ = forward(e); if state == .began || state == .changed { state = .changed } }
    override func touchesEnded(with e: NSEvent) {
        let n = forward(e)
        if n == 0 { state = (state == .began || state == .changed) ? .ended : .failed }
    }
    override func touchesCancelled(with e: NSEvent) {
        (view as? TouchView)?.touchesCancelledBySystem()
        state = (state == .began || state == .changed) ? .cancelled : .failed
    }
}

// MARK: - Overlay

final class TouchView: NSView {
    let injector: Injector
    weak var bridge: Bridge?

    private enum Mode { case idle, pending, mouse, multi, dead }
    private enum MultiKind { case undecided, scroll, zoom }
    private var mode = Mode.idle
    private var lastCount = 0

    // one finger
    private var primary: NSObject?
    private var downPoint = CGPoint.zero      // where the finger first landed: the press goes HERE (swipeys)
    private var lastPoint = CGPoint.zero
    private var pendingDown: DispatchWorkItem?
    private var downPosted = false            // synthetic left button is currently held in grandMA3
    private var downInFlight = false
    private var upWanted = false

    // two or more fingers
    private var multiKind = MultiKind.undecided
    private var multiStart = Date()
    private var multiMaxFingers = 0
    private var multiCount = 0
    private var startCentroid = NSPoint.zero, lastCentroid = NSPoint.zero
    private var startSpread: CGFloat = 0, lastSpread: CGFloat = 0
    private var travel: CGFloat = 0
    private var accX = 0.0, accY = 0.0, accZoom = 0.0
    private var panDown = false, panInFlight = false, panEndWanted = false
    private var secondary: NSObject?           // a second finger that landed while the first is pressing
    private var secStart = Date(), secStartPt = NSPoint.zero, secLast = NSPoint.zero
    private var caughtDragLogged = false
    private var dragging = false               // hold+tap mode: the held finger has started moving (it's a drag)
    private var firstFingerPoint: CGPoint?    // where the first finger of a multi-finger touch landed (edit target)

    init(frame: NSRect, injector: Injector) {
        self.injector = injector
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        addGestureRecognizer(RawTouchRecognizer())
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: drawing (tint, hole, touch marker)

    private var mark: NSPoint?
    private var hole: NSPoint?
    private let holeRadius: CGFloat = 48

    override func draw(_ r: NSRect) {
        // Must be >= ~3/255 alpha: fully (or rounding-to-zero) transparent pixels are click/touch-through in WindowServer.
        if Settings.showTint { NSColor.systemGreen.withAlphaComponent(0.08).setFill() } else { NSColor(white: 0, alpha: 0.012).setFill() }
        r.fill()
        if let h = hole, let ctx = NSGraphicsContext.current {
            ctx.saveGraphicsState(); ctx.compositingOperation = .copy
            NSColor.clear.setFill()
            NSBezierPath(ovalIn: NSRect(x: h.x - holeRadius, y: h.y - holeRadius, width: holeRadius * 2, height: holeRadius * 2)).fill()
            ctx.restoreGraphicsState()
        }
        if Settings.showTouches, !Settings.holeMode, let m = mark {
            NSColor.systemRed.setStroke(); NSColor.systemRed.withAlphaComponent(0.35).setFill()
            let c = NSBezierPath(ovalIn: NSRect(x: m.x - 9, y: m.y - 9, width: 18, height: 18)); c.fill(); c.lineWidth = 2; c.stroke()
        }
    }

    // Any mouse event that reaches the overlay is one that did NOT reach grandMA3. We never act on it (no loops).
    override func mouseDown(with e: NSEvent) { log("!! overlay caught a mouseDown (did not reach grandMA3)") }
    override func mouseDragged(with e: NSEvent) { if !caughtDragLogged { caughtDragLogged = true; log("!! overlay caught a mouseDragged (drag not reaching grandMA3)") } }
    override func mouseUp(with e: NSEvent) { log("!! overlay caught a mouseUp (did not reach grandMA3)") }
    override func rightMouseDown(with e: NSEvent) { log("!! overlay caught a rightMouseDown (did not reach grandMA3)") }
    override func scrollWheel(with e: NSEvent) { if verbose { log("!! overlay caught a scroll (did not reach grandMA3)") } }

    // MARK: coordinates

    /// View point -> global CG point (calibrated). This is where we click.
    private func cg(_ v: NSPoint) -> CGPoint {
        let s = window?.convertPoint(toScreen: convert(v, to: nil)) ?? v
        let p = Calibration.apply(cgPoint(fromAppKit: s))
        if Settings.showTouches { mark = viewPoint(p); needsDisplay = true }
        return p
    }
    private func viewPoint(_ p: CGPoint) -> NSPoint {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        guard let w = window else { return .zero }
        return convert(w.convertPoint(fromScreen: NSPoint(x: p.x, y: primaryH - p.y)), from: nil)
    }

    // MARK: getting our synthetic events past our own overlay

    private func openHole(_ p: CGPoint) {
        guard Settings.holeMode, Settings.injection == .system else { return }
        let v = viewPoint(p)
        if let h = hole, hypot(h.x - v.x, h.y - v.y) < 10 { return }
        hole = v
        display(); CATransaction.flush()
    }
    private func closeHole() {
        guard hole != nil else { return }
        hole = nil
        display(); CATransaction.flush()
    }
    private func closeHoleSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self, !self.downPosted, !self.downInFlight, self.mode != .multi else { return }
            self.closeHole()
        }
    }

    // MARK: touch state machine

    func touchesCancelledBySystem() {
        if verbose { log("touches cancelled by macOS (fingers were \(lastCount))") }
        touchesUpdated([:], cancelled: true)
    }

    func touchesUpdated(_ cur: [NSObject: NSPoint], cancelled: Bool = false) {
        let n = cur.count
        if n != lastCount { if verbose { log("fingers=\(n)") }; lastCount = n }

        switch mode {
        case .idle:
            if n == 1, let (k, v) = cur.first {
                primary = k; downPoint = cg(v); lastPoint = downPoint
                downPosted = false; downInFlight = false; upWanted = false
                mode = .pending
                let work = DispatchWorkItem { [weak self] in self?.commitDown() }
                pendingDown = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Settings.pressDelayMs / 1000, execute: work)
            } else if n >= 2 {
                beginMulti(cur)
            }

        case .pending:
            if n == 0 {                                   // lifted before the press delay: a quick tap
                pendingDown?.cancel(); pendingDown = nil
                mode = .idle
                if !cancelled { upWanted = true; sendDown() }
            } else if n >= 2 {                            // second finger arrived in time: not a press at all
                pendingDown?.cancel(); pendingDown = nil
                beginMulti(cur)
                firstFingerPoint = downPoint
            } else if let k = primary, let v = cur[k] {
                lastPoint = cg(v)
            }

        case .mouse:
            if let k = primary, let v = cur[k] {
                lastPoint = cg(v)
                if downPosted {
                    if Settings.holdTapEdit && !dragging {
                        // Overlay is solid while the finger rests (so a second finger can be seen). Once it moves,
                        // it's a drag: go click-through for the rest of this touch so the movement reaches grandMA3.
                        if hypot(lastPoint.x - downPoint.x, lastPoint.y - downPoint.y) > 6 {
                            dragging = true; secondary = nil
                            bridge?.setDragHold(true)
                            if verbose { log("drag started (overlay click-through)") }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                                guard let self, self.downPosted else { return }
                                self.injector.mouse(.leftMouseDragged, at: self.lastPoint)
                            }
                        }
                    } else {
                        openHole(lastPoint); injector.mouse(.leftMouseDragged, at: lastPoint)
                    }
                }
                if Settings.holdTapEdit && !dragging { trackSecondary(cur) }
            } else {                                      // the pressing finger lifted
                if downPosted { sendUp() } else { upWanted = true }
                mode = n == 0 ? .idle : .dead
            }

        case .multi:
            if n == 0 { endMulti(cancelled: cancelled) } else if n >= 2 { updateMulti(cur) } else { multiCount = 1 }

        case .dead:
            if n == 0 { mode = .idle }
        }
    }

    // ---- hold one finger + tap a second -> console-style edit ----

    private func trackSecondary(_ cur: [NSObject: NSPoint]) {
        if let sk = secondary {
            if let v = cur[sk] { secLast = v; return }
            secondary = nil
            let quick = Date().timeIntervalSince(secStart) < 0.5 && hypot(secLast.x - secStartPt.x, secLast.y - secStartPt.y) < 20
            if verbose { log("second finger lifted (quick tap=\(quick))") }
            if quick && downPosted { holdTapEdit() }
        } else if let (k, v) = cur.first(where: { $0.key != primary }) {
            secondary = k; secStart = Date(); secStartPt = v; secLast = v
            if verbose { log("second finger seen during hold") }
        }
    }

    private func holdTapEdit() {
        let object = downPoint, here = lastPoint
        mode = .dead                                       // ignore the held finger until everything lifts
        bridge?.setDragHold(true)                          // fingers are latched; let our button events through
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else { return }
            // Left is held on the object. Adding right makes it MA3's "both buttons = scroll" gesture, which
            // should cancel the press without calling the object; then release both.
            self.injector.rightButton(true, at: here)
            self.injector.rightButton(false, at: here)
            self.injector.mouse(.leftMouseUp, at: here)
            self.downPosted = false; self.upWanted = false
            if verbose { log("hold+tap: cancelled press at \(here), editing \(object)") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.injector.rightClick(at: object)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in self?.bridge?.setDragHold(false) }
            }
        }
    }

    // ---- one finger -> left mouse ----

    private func commitDown() {
        pendingDown = nil
        guard mode == .pending else { return }
        mode = .mouse
        sendDown()
    }

    private func sendDown() {
        let at = downPoint
        downInFlight = true; secondary = nil; caughtDragLogged = false; dragging = false
        bridge?.setDragHold(true)                         // classic mode: overlay click-through while pressed
        openHole(at)                                      // hole mode: hole under the pointer instead
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else { return }
            self.downInFlight = false
            self.injector.mouse(.leftMouseDown, at: at)
            self.downPosted = true
            if verbose { log("down \(at)") }
            if self.mode == .mouse, self.lastPoint != at { self.openHole(self.lastPoint); self.injector.mouse(.leftMouseDragged, at: self.lastPoint) }
            if self.upWanted { self.sendUp() }
            else if Settings.holdTapEdit {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.downPosted, !self.dragging else { return }   // never during a drag
                    self.bridge?.setDragHold(false)        // overlay solid again while the finger rests
                }
            }
        }
    }

    private func sendUp() {
        if Settings.holdTapEdit, Settings.injection == .system, bridge?.dragHold == false {
            // Overlay is solid (finger was resting): step aside for the release so it reaches grandMA3.
            let at = lastPoint
            downPosted = false; upWanted = false
            bridge?.setDragHold(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                self.injector.mouse(.leftMouseUp, at: at)
                if verbose { log("up \(at) (after resting hold)") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    guard let self, !self.downPosted, !self.downInFlight else { return }
                    self.bridge?.setDragHold(false)
                }
            }
            return
        }
        openHole(lastPoint)
        injector.mouse(.leftMouseUp, at: lastPoint)
        downPosted = false; upWanted = false
        bridge?.setDragHold(false)
        closeHoleSoon()
        if verbose { log("up \(lastPoint)") }
    }

    // ---- two or more fingers -> edit tap / scroll / zoom ----

    private func centroid(_ cur: [NSObject: NSPoint]) -> NSPoint {
        let n = CGFloat(cur.count)
        return NSPoint(x: cur.values.reduce(0) { $0 + $1.x } / n, y: cur.values.reduce(0) { $0 + $1.y } / n)
    }
    private func spread(_ cur: [NSObject: NSPoint]) -> CGFloat {
        let c = centroid(cur)
        return cur.values.reduce(0) { $0 + hypot($1.x - c.x, $1.y - c.y) } / CGFloat(cur.count) * 2
    }

    private func beginMulti(_ cur: [NSObject: NSPoint]) {
        mode = .multi; multiKind = .undecided
        multiStart = Date(); multiMaxFingers = cur.count; multiCount = cur.count
        startCentroid = centroid(cur); lastCentroid = startCentroid
        startSpread = spread(cur); lastSpread = startSpread
        travel = 0; accX = 0; accY = 0; accZoom = 0
        panDown = false; panInFlight = false; panEndWanted = false
        firstFingerPoint = nil
    }

    private func updateMulti(_ cur: [NSObject: NSPoint]) {
        let c = centroid(cur), s = spread(cur)
        if cur.count != multiCount {                      // a finger joined or left: re-baseline, don't jump
            multiCount = cur.count; multiMaxFingers = max(multiMaxFingers, cur.count)
            lastCentroid = c; lastSpread = s
            return
        }
        let ddx = Double(c.x - lastCentroid.x), ddy = Double(c.y - lastCentroid.y), ds = Double(s - lastSpread)
        lastCentroid = c; lastSpread = s
        travel = max(travel, hypot(c.x - startCentroid.x, c.y - startCentroid.y))

        if multiKind == .undecided {
            // Decide once either measure is clearly moving, by which one dominates. (A pinch with one finger
            // resting moves the centroid by half the spread change, so compare the two rather than racing thresholds.)
            let spreadChange = abs(s - startSpread)
            guard max(spreadChange, travel) > 12 else { return }
            multiKind = (multiMaxFingers == 2 && spreadChange > travel * 1.2) ? .zoom : .scroll
            if verbose { log("\(multiKind == .zoom ? "zoom" : "scroll") began with \(multiMaxFingers) fingers (spread \(Int(spreadChange)) vs travel \(Int(travel)))") }
            bridge?.setGesturePassThrough(true)           // classic mode; all fingers are already down
            if multiKind == .scroll && Settings.buttonScroll {
                let start = cg(startCentroid), option = multiMaxFingers >= 3
                panInFlight = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                    guard let self else { return }
                    self.panInFlight = false
                    self.injector.bothDown(at: start, option: option)
                    self.panDown = true
                    self.injector.bothDrag(to: self.cg(self.lastCentroid))
                    if self.panEndWanted { self.finishPan() }
                }
                return
            }
        }
        let p = cg(c)
        switch multiKind {
        case .scroll where Settings.buttonScroll:
            if panDown { injector.bothDrag(to: p) }       // content follows the fingers 1:1, in any direction
        case .scroll:
            let sign: Double = Settings.invertScroll ? -1 : 1
            accY += -ddy * Settings.scrollGain * sign     // natural: content follows the fingers
            accX += ddx * Settings.scrollGain * sign
            let px = 16.0
            let ly = Int32(accY / px), lx = Int32(accX / px)
            accY -= Double(ly) * px; accX -= Double(lx) * px
            if ly != 0 || lx != 0 { openHole(p); injector.wheel(dy: ly, dx: lx, at: p) }
        case .zoom:
            accZoom += ds * Settings.pinchGain
            let step = 22.0                               // points of finger spread per wheel notch
            let nz = Int32(accZoom / step)
            accZoom -= Double(nz) * step
            if nz != 0 { openHole(p); injector.wheel(dy: Settings.invertZoom ? -nz : nz, at: p) }
        case .undecided: break
        }
    }

    private func finishPan() {
        injector.bothUp(at: cg(lastCentroid))
        panDown = false; panEndWanted = false
        bridge?.setGesturePassThrough(false)
    }

    private func endMulti(cancelled: Bool) {
        if panInFlight { panEndWanted = true; mode = .idle; if verbose { log("scroll ended") }; return }
        if panDown { finishPan(); mode = .idle; if verbose { log("scroll ended") }; return }
        let dur = Date().timeIntervalSince(multiStart)
        let wasTap = !cancelled && multiKind == .undecided && multiMaxFingers == 2 && dur < 0.4 && travel < 14
        bridge?.setGesturePassThrough(false)
        mode = .idle
        if wasTap {
            // two-finger tap = Edit. On onPC the mouse equivalent is a right click.
            let p = firstFingerPoint ?? cg(startCentroid)
            openHole(p)
            bridge?.withPassThrough { [weak self] in self?.injector.rightClick(at: p); self?.closeHoleSoon() }
        } else {
            if verbose && multiKind != .undecided { log("\(multiKind == .zoom ? "zoom" : "scroll") ended") }
            closeHoleSoon()
        }
    }
}

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Trackpad watcher (MultitouchSupport, read-only)

typealias MTDeviceRef = UnsafeMutableRawPointer
typealias MTContactCallback = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
var trackpadFingerCount: Int32 = 0
let trackpadCallback: MTContactCallback = { _, _, n, _, _ in
    DispatchQueue.main.async { Bridge.shared?.trackpadFingers(n) }
    return 0
}
func startTrackpadWatcher() {
    guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
          let listSym = dlsym(h, "MTDeviceCreateList"), let regSym = dlsym(h, "MTRegisterContactFrameCallback"),
          let startSym = dlsym(h, "MTDeviceStart"), let sizeSym = dlsym(h, "MTDeviceGetSensorDimensions") else {
        log("trackpad watcher unavailable (MultitouchSupport missing)"); return
    }
    typealias ListF = @convention(c) () -> Unmanaged<CFArray>
    typealias RegF = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    typealias StartF = @convention(c) (MTDeviceRef, Int32) -> Int32
    typealias SizeF = @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
    let list = unsafeBitCast(listSym, to: ListF.self)().takeRetainedValue() as [AnyObject]
    for obj in list {
        let dev = Unmanaged.passUnretained(obj).toOpaque()
        var rows: Int32 = 0, cols: Int32 = 0
        _ = unsafeBitCast(sizeSym, to: SizeF.self)(dev, &rows, &cols)
        // the touchscreen shows up as a 1x1 placeholder; only watch real sensors (trackpads, Magic Trackpad)
        guard rows > 1 && cols > 1 else { continue }
        unsafeBitCast(regSym, to: RegF.self)(dev, trackpadCallback)
        _ = unsafeBitCast(startSym, to: StartF.self)(dev, 0)
        log("watching trackpad sensor \(cols)x\(rows)")
    }
}

// MARK: - Bridge

final class Bridge: NSObject {
    static var shared: Bridge?
    let injector = Injector()
    var overlays: [CGWindowID: OverlayPanel] = [:]
    var ma3Front = false
    var trackpadBusy = false
    var trackpadReleaseWork: DispatchWorkItem?
    var passThroughDepth = 0
    var gesturePassThrough = false
    var dragHold = false
    var shouldIgnore: Bool { trackpadBusy || passThroughDepth > 0 || gesturePassThrough || dragHold }
    /// One-finger press in progress: overlay stays click-through until the finger lifts (system injection only).
    func setDragHold(_ on: Bool) {
        guard (Settings.injection == .system && !Settings.holeMode) || !on else { return }
        if dragHold != on { dragHold = on; applyIgnore() }
    }
    var signalSources: [DispatchSourceSignal] = []
    var statusItem: NSStatusItem!
    var lastCanInject: Bool?
    /// Posting synthetic input needs either the classic Accessibility grant or the PostEvent grant
    /// (macOS 27 shows both under "Device Control and Data Access").
    static var canInject: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    override init() {
        super.init()
        Bridge.shared = self
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.syncOverlays() }
        startTrackpadWatcher()
        GestureGuard.sync()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in GestureGuard.restore() }
        for sig in [SIGTERM, SIGINT, SIGHUP] {                 // restore even if we're killed politely (logout, pkill)
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { GestureGuard.restore(); exit(0) }
            src.resume(); signalSources.append(src)
        }
        buildMenu()
        frontChanged()
        let ax = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        let post = CGPreflightPostEventAccess()
        if !post { _ = CGRequestPostEventAccess() }
        log("MA3Touch started. accessibility=\(ax) postEvents=\(post) postEventsAfterRequest=\(CGPreflightPostEventAccess()) injection=\(Settings.injection.rawValue)")
        if !Bridge.canInject { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.explainPermission() } }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            let now = Bridge.canInject
            if now != self?.lastCanInject { log("permission changed: canInject=\(now) (ax=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess()))"); self?.lastCanInject = now; self?.refreshMenu() }
        }
    }

    func explainPermission() {
        let a = NSAlert()
        a.messageText = "MA3 Touch needs permission to control your Mac"
        a.informativeText = """
        MA3 Touch turns your touches on the screen into clicks, drags and scrolls for grandMA3. macOS only allows that for apps you approve.

        In System Settings → Privacy & Security → Device Control and Data Access (called Accessibility on some versions), switch on MA3 Touch. It starts working as soon as you do.

        MA3 Touch only acts while grandMA3 is the app in front. It does not record your screen or keystrokes.
        """
        a.addButton(withTitle: "Open System Settings")
        a.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { openAX() }
    }

    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
    var startsAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    @objc func toggleStartAtLogin() {
        do { if startsAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch {
            log("start at login failed: \(error.localizedDescription)")
            let a = NSAlert(); a.messageText = "Couldn't change Start at login"
            a.informativeText = "Move MA3 Touch to your Applications folder, open it from there, and try again.\n\n(\(error.localizedDescription))"
            NSApp.activate(ignoringOtherApps: true); a.runModal()
        }
        refreshMenu()
    }

    func isMA3(_ app: NSRunningApplication?) -> Bool {
        guard let n = app?.localizedName?.lowercased() else { return false }
        return n.contains("grandma3") && !n.contains("terminal")
    }

    @objc func frontChanged() {
        let front = NSWorkspace.shared.frontmostApplication
        ma3Front = isMA3(front)
        if ma3Front, let pid = front?.processIdentifier { injector.targetPID = pid }
        GestureGuard.sync()
        syncOverlays()
        if statusItem != nil { refreshMenu() }
    }

    func syncOverlays() {
        // without Accessibility our injected events are dropped, so never cover MA3 (it would just swallow touches)
        guard Settings.enabled, ma3Front, injector.targetPID != 0, Bridge.canInject, calibrator == nil else {
            overlays.values.forEach { $0.orderOut(nil) }; return
        }
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var seen = Set<CGWindowID>()
        var frontMostID: CGWindowID = 0
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == injector.targetPID,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let bw = b["Width"], let bh = b["Height"], bw > 100, bh > 100 else { continue }
            if frontMostID == 0 { frontMostID = id }
            seen.insert(id)
            let frame = appKitRect(fromCG: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: bw, height: bh))
            let panel = overlays[id] ?? makeOverlay(for: id)
            if panel.frame != frame { panel.setFrame(frame, display: true); panel.contentView?.frame = NSRect(origin: .zero, size: frame.size) }
            panel.contentView?.needsDisplay = true
            if panel.ignoresMouseEvents != shouldIgnore { panel.ignoresMouseEvents = shouldIgnore }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        if !gesturePassThrough && passThroughDepth == 0 && frontMostID != 0 { injector.targetWindowID = frontMostID }
        for (id, p) in overlays where !seen.contains(id) { p.orderOut(nil); overlays[id] = nil }
    }

    func makeOverlay(for id: CGWindowID) -> OverlayPanel {
        let p = OverlayPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces, .ignoresCycle]
        let v = TouchView(frame: .zero, injector: injector)
        v.bridge = self
        p.contentView = v
        overlays[id] = p
        log("overlay for MA3 window \(id)")
        return p
    }

    func applyIgnore() {
        let ig = shouldIgnore
        overlays.values.forEach { if $0.ignoresMouseEvents != ig { $0.ignoresMouseEvents = ig } }
    }

    /// System-wide injection is hit-tested by WindowServer, so our own overlay would catch the synthetic click.
    /// Step aside only for a moment around the mouse-down (drags/up then follow MA3's implicit mouse grab),
    /// so a second finger landing a moment later still reaches the overlay.
    func withPassThrough(_ body: @escaping () -> Void) {
        guard Settings.injection == .system else { body(); return }
        if Settings.holeMode { DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { body() }; return }
        passThroughDepth += 1; applyIgnore()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
            body()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self else { return }
                self.passThroughDepth = max(0, self.passThroughDepth - 1); self.applyIgnore()
            }
        }
    }
    /// During a 2+ finger gesture every finger is already latched to the overlay, so it can step aside for the wheel events.
    func setGesturePassThrough(_ on: Bool) {
        guard (Settings.injection == .system && !Settings.holeMode) || !on else { return }
        if gesturePassThrough != on { gesturePassThrough = on; applyIgnore() }
    }

    // trackpad finger down -> click-through overlay so the trackpad drives MA3 natively
    func trackpadFingers(_ n: Int32) {
        if n > 0 {
            trackpadReleaseWork?.cancel(); trackpadReleaseWork = nil
            if !trackpadBusy { trackpadBusy = true; applyIgnore() }
        } else if trackpadBusy && trackpadReleaseWork == nil {
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.trackpadBusy = false; self.trackpadReleaseWork = nil
                self.applyIgnore()
            }
            trackpadReleaseWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w) // allow momentum scroll / late clicks
        }
    }

    // MARK: menu

    func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "hand.point.up.left", accessibilityDescription: "MA3 Touch")
        refreshMenu()
    }
    func refreshMenu() {
        let m = NSMenu()
        func item(_ title: String, _ sel: Selector, on: Bool? = nil, tag: Int = 0, in menu: NSMenu? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; i.tag = tag
            if let on { i.state = on ? .on : .off }; (menu ?? m).addItem(i)
        }
        let status = !Bridge.canInject ? "needs permission" : !Settings.enabled ? "off" : ma3Front ? "active in grandMA3" : "waiting for grandMA3"
        m.addItem(NSMenuItem(title: "MA3 Touch \(version) — \(status)", action: nil, keyEquivalent: ""))
        if !Bridge.canInject { item("⚠︎ Grant Device Control permission…", #selector(openAX)) }
        m.addItem(.separator())
        item("Enabled", #selector(toggleEnabled), on: Settings.enabled)
        item("Start at login", #selector(toggleStartAtLogin), on: startsAtLogin)
        m.addItem(.separator())
        item("Console-style scroll (2 fingers pan, 3 scroll screen)", #selector(toggleButtonScroll), on: Settings.buttonScroll)
        item("Hold + tap to edit (console style)", #selector(toggleHoldTapEdit), on: Settings.holdTapEdit)
        item("Turn off macOS touch gestures in grandMA3", #selector(toggleManageGestures), on: Settings.manageGestures)
        item("Invert pinch zoom", #selector(toggleInvertZoom), on: Settings.invertZoom)
        if !Settings.buttonScroll {
            item("Invert scroll direction", #selector(toggleInvert), on: Settings.invertScroll)
            for (label, g) in [("Scroll speed: slow", 0.5), ("Scroll speed: normal", 1.0), ("Scroll speed: fast", 2.0)] {
                item(label, #selector(setScrollGain), on: abs(Settings.scrollGain - g) < 0.01, tag: Int(g * 100))
            }
        }
        m.addItem(.separator())
        let t = NSMenu()
        item("Show touch area tint", #selector(toggleTint), on: Settings.showTint, in: t)
        item("Show touch points", #selector(toggleShowTouches), on: Settings.showTouches, in: t)
        item("Detailed log", #selector(toggleVerbose), on: verbose, in: t)
        item("Open log", #selector(openLog), in: t)
        let ti = NSMenuItem(title: "Troubleshooting", action: nil, keyEquivalent: ""); ti.submenu = t; m.addItem(ti)
        item("Quit MA3 Touch", #selector(quit))
        statusItem.menu = m
    }
    @objc func toggleEnabled() { Settings.enabled.toggle(); GestureGuard.sync(); syncOverlays(); refreshMenu() }
    @objc func toggleManageGestures() { Settings.manageGestures.toggle(); GestureGuard.sync(); refreshMenu() }
    @objc func toggleInvertZoom() { Settings.invertZoom.toggle(); refreshMenu() }
    @objc func toggleInvert() { Settings.invertScroll.toggle(); refreshMenu() }
    @objc func toggleHoldTapEdit() { Settings.holdTapEdit.toggle(); log("holdTapEdit=\(Settings.holdTapEdit)"); dragHold = false; applyIgnore(); refreshMenu() }
    @objc func toggleButtonScroll() { Settings.buttonScroll.toggle(); log("buttonScroll=\(Settings.buttonScroll)"); refreshMenu() }
    @objc func toggleHoleMode() {
        Settings.holeMode.toggle(); log("holeMode=\(Settings.holeMode)")
        dragHold = false; gesturePassThrough = false; passThroughDepth = 0; applyIgnore(); refreshMenu()
    }
    @objc func toggleShowTouches() { Settings.showTouches.toggle(); overlays.values.forEach { $0.contentView?.needsDisplay = true }; refreshMenu() }
    @objc func resetCalibration() { Settings.cal = [1, 0, 1, 0]; log("calibration reset"); refreshMenu() }
    var calibrator: Calibrator?
    @objc func startCalibration() {
        overlays.values.forEach { $0.orderOut(nil) }
        calibrator = Calibrator { [weak self] in self?.calibrator = nil; self?.refreshMenu(); self?.syncOverlays() }
    }
    @objc func toggleTint() { Settings.showTint.toggle(); overlays.values.forEach { $0.contentView?.needsDisplay = true }; refreshMenu() }
    @objc func setInjection(_ s: NSMenuItem) { Settings.injection = s.tag == 0 ? .direct : .system; log("injection=\(Settings.injection.rawValue)"); refreshMenu() }
    @objc func setScrollGain(_ s: NSMenuItem) { Settings.scrollGain = Double(s.tag) / 100; refreshMenu() }
    @objc func toggleVerbose() { verbose.toggle(); UserDefaults.standard.set(verbose, forKey: "verbose"); refreshMenu() }
    @objc func openLog() { NSWorkspace.shared.open(logURL) }
    @objc func openAX() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }
    @objc func quit() { GestureGuard.restore(); NSApp.terminate(nil) }
}

// MARK: - Calibration

/// Full-screen panel with 5 crosshairs. The user taps the centre of each; we fit reported -> target per axis.
final class Calibrator: NSObject {
    private let panel: CalPanel
    private let view: CalView
    private let done: () -> Void

    init(done: @escaping () -> Void) {
        self.done = done
        let scr = NSScreen.screens.first(where: { $0.touchCapabilities.contains(.multiTouch) }) ?? NSScreen.main!
        panel = CalPanel(contentRect: scr.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        view = CalView(frame: NSRect(origin: .zero, size: scr.frame.size))
        super.init()
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = NSColor(white: 0, alpha: 0.85)
        panel.contentView = view
        view.onFinish = { [weak self] pairs in self?.finish(pairs) }
        panel.setFrame(scr.frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        log("calibration started on \(scr.localizedName) \(scr.frame)")
    }

    private func finish(_ pairs: [(reported: CGPoint, target: CGPoint)]?) {
        panel.orderOut(nil)
        if let pairs, pairs.count >= 3 {
            let (ax, bx) = Calibration.fit(pairs.map { Double($0.reported.x) }, pairs.map { Double($0.target.x) })
            let (ay, by) = Calibration.fit(pairs.map { Double($0.reported.y) }, pairs.map { Double($0.target.y) })
            Settings.cal = [ax, bx, ay, by]
            for p in pairs { log(String(format: "cal point target=(%.0f,%.0f) reported=(%.0f,%.0f) error=(%+.1f,%+.1f)", p.target.x, p.target.y, p.reported.x, p.reported.y, p.reported.x - p.target.x, p.reported.y - p.target.y)) }
            log(String(format: "calibration saved: x = %.4f*x %+.1f, y = %.4f*y %+.1f", ax, bx, ay, by))
        } else {
            log("calibration cancelled")
        }
        done()
    }
}

final class CalPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class CalView: NSView {
    var onFinish: (([(reported: CGPoint, target: CGPoint)]?) -> Void)?
    private var targets: [NSPoint] = []
    private var index = 0
    private var pairs: [(reported: CGPoint, target: CGPoint)] = []
    private var lastHit: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        let w = frame.width, h = frame.height
        targets = [NSPoint(x: w * 0.12, y: h * 0.85), NSPoint(x: w * 0.88, y: h * 0.85), NSPoint(x: w * 0.5, y: h * 0.5),
                   NSPoint(x: w * 0.12, y: h * 0.15), NSPoint(x: w * 0.88, y: h * 0.15)]
        let tap = NSPressGestureRecognizer(target: self, action: #selector(onPress(_:)))
        tap.minimumPressDuration = 0; tap.allowableMovement = 1_000_000
        addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { onFinish?(nil) } }   // Esc cancels

    private func toCG(_ v: NSPoint) -> CGPoint {
        let s = window?.convertPoint(toScreen: convert(v, to: nil)) ?? v
        return cgPoint(fromAppKit: s)
    }

    @objc func onPress(_ g: NSPressGestureRecognizer) {
        guard g.state == .ended, index < targets.count else { return }
        let v = convert(g.location(in: nil), from: nil)
        lastHit = v
        pairs.append((reported: toCG(v), target: toCG(targets[index])))
        index += 1
        needsDisplay = true
        if index == targets.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.onFinish?(self?.pairs) }
        }
    }

    override func draw(_ r: NSRect) {
        NSColor(white: 0, alpha: 0.85).setFill(); r.fill()
        let msg = index < targets.count
            ? "Touch calibration — tap the CENTRE of the cross with one finger, the way you'd tap a button  (\(index + 1) of \(targets.count))   ·   Esc to cancel"
            : "Done — saving calibration"
        (msg as NSString).draw(at: NSPoint(x: 40, y: bounds.height - 60), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: NSColor.white])
        if index < targets.count {
            let t = targets[index]
            NSColor.systemYellow.setStroke()
            let p = NSBezierPath(); p.lineWidth = 2
            p.move(to: NSPoint(x: t.x - 30, y: t.y)); p.line(to: NSPoint(x: t.x + 30, y: t.y))
            p.move(to: NSPoint(x: t.x, y: t.y - 30)); p.line(to: NSPoint(x: t.x, y: t.y + 30))
            p.appendOval(in: NSRect(x: t.x - 12, y: t.y - 12, width: 24, height: 24)); p.stroke()
        }
        if let h = lastHit {
            NSColor.systemRed.setFill(); NSBezierPath(ovalIn: NSRect(x: h.x - 5, y: h.y - 5, width: 10, height: 10)).fill()
        }
    }
}

// MARK: - main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let bridge = Bridge()
app.run()
