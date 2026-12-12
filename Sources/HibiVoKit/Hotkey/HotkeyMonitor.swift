import AppKit
import CoreGraphics
import Foundation
import OSLog

/// Listens for the global dictation hotkey via a CGEventTap.
///
/// An active (non listen-only) tap is used so the shortcut keystroke itself can be swallowed.
/// It requires the Accessibility permission.
///
/// The tap runs on a thread of its own rather than the main run loop. The system holds every key
/// event until an active tap answers, and disables a tap that takes too long. Starting the audio
/// engine for the dictation that the trigger press begins blocks the main thread for a second or
/// more with a Bluetooth microphone; a tap on the main thread then timed out, so the M of trigger+M
/// reached the frontmost app instead and the meeting never started. Actions are handed to the main
/// actor in the order the keys were pressed.
@MainActor
public final class HotkeyMonitor {
    /// Called on the main actor with the action and when the key event actually happened, which can
    /// be well before it is handled if the main thread was busy (e.g. starting the audio engine).
    public var onAction: (@MainActor (HotkeyAction, ContinuousClock.Instant) -> Void)?

    private let context: HotkeyTapContext
    private var tap: CFMachPort?
    private var runLoop: HotkeyRunLoop?
    private let log = Logger(subsystem: "io.github.mori-ri.hibivo", category: "hotkey")

    public init(trigger: HotkeyTrigger) {
        context = HotkeyTapContext(interpreter: HotkeyInterpreter(trigger: trigger))
    }

    public var isRunning: Bool { tap != nil }

    public var trigger: HotkeyTrigger {
        get { context.withInterpreter { $0.trigger } }
        set {
            context.withInterpreter {
                $0.trigger = newValue
                $0.reset()
            }
        }
    }

    /// Lets the interpreter know whether Esc should be captured.
    public var isRecording: Bool {
        get { context.withInterpreter { $0.isRecording } }
        set { context.withInterpreter { $0.isRecording = newValue } }
    }

    /// Returns false when the tap could not be created (usually missing Accessibility permission).
    @discardableResult
    public func start() -> Bool {
        guard tap == nil else { return true }
        context.setDeliver { [weak self] action, occurredAt in
            // The main queue runs blocks in the order they were added, so actions keep the key order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.onAction?(action, occurredAt)
                }
            }
        }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << systemDefinedEventType)

        guard
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: hotkeyTapCallback,
                userInfo: Unmanaged.passUnretained(context).toOpaque()
            )
        else {
            log.error("CGEvent.tapCreate failed; Accessibility permission is probably missing")
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            log.error("Couldn't create the run loop source for the event tap")
            CFMachPortInvalidate(tap)
            return false
        }
        context.setTap(tap)
        runLoop = HotkeyRunLoop.start(source)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        return true
    }

    public func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            // Also removes the source from the tap thread's run loop.
            CFMachPortInvalidate(tap)
        }
        runLoop?.stop()
        runLoop = nil
        tap = nil
        context.setTap(nil)
        context.withInterpreter { $0.reset() }
    }
}

/// What the tap thread shares with the main actor: the interpreter, the tap to re-enable, and where
/// actions go. Every field is guarded by `lock`.
private final class HotkeyTapContext: @unchecked Sendable {
    private let lock = NSLock()
    private var interpreter: HotkeyInterpreter
    private var tap: CFMachPort?
    private var deliver: (@Sendable (HotkeyAction, ContinuousClock.Instant) -> Void)?
    private let log = Logger(subsystem: "io.github.mori-ri.hibivo", category: "hotkey")

    init(interpreter: HotkeyInterpreter) {
        self.interpreter = interpreter
    }

    func withInterpreter<R>(_ body: (inout HotkeyInterpreter) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&interpreter)
    }

    func setTap(_ tap: CFMachPort?) {
        lock.lock()
        defer { lock.unlock() }
        self.tap = tap
    }

    func setDeliver(_ deliver: @escaping @Sendable (HotkeyAction, ContinuousClock.Instant) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        self.deliver = deliver
    }

    /// Runs on the tap thread. Returns whether to swallow the event.
    func handle(type: CGEventType, event keyEvent: KeyEvent?, occurredAt: ContinuousClock.Instant) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // Re-enable and keep the held state: if the release was missed, the next press/release
            // pair recovers, and recordings are time-capped.
            log.notice("Event tap was disabled (\(type.rawValue)); re-enabling")
            lock.lock()
            let tap = self.tap
            lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        default:
            guard let keyEvent else { return false }
            lock.lock()
            let output = interpreter.handle(keyEvent)
            let deliver = self.deliver
            lock.unlock()
            if let action = output.action { deliver?(action, occurredAt) }
            return output.consume
        }
    }
}

/// The thread the event tap runs on. Its run loop serves nothing else, so the tap answers at once
/// however busy the main thread is.
private final class HotkeyRunLoop: @unchecked Sendable {
    private let source: CFRunLoopSource
    private let ready = DispatchSemaphore(value: 0)
    /// Set once by the thread before `ready` is signalled; read only after that.
    private var runLoop: CFRunLoop?

    private init(source: CFRunLoopSource) {
        self.source = source
    }

    /// Starts the thread and returns once the source is on its run loop.
    static func start(_ source: CFRunLoopSource) -> HotkeyRunLoop {
        let loop = HotkeyRunLoop(source: source)
        let thread = Thread { loop.run() }
        thread.name = "io.github.mori-ri.hibivo.hotkey"
        thread.qualityOfService = .userInteractive
        thread.start()
        loop.ready.wait()
        return loop
    }

    private func run() {
        let current: CFRunLoop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(current, source, .commonModes)
        runLoop = current
        ready.signal()
        // Returns once the loop is stopped or its source is invalidated.
        CFRunLoopRun()
    }

    func stop() {
        if let runLoop { CFRunLoopStop(runLoop) }
    }
}

private func hotkeyTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let keyEvent: KeyEvent? =
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            KeyEvent(
                kind: type == .keyDown ? .keyDown : type == .keyUp ? .keyUp : .flagsChanged,
                keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
                flags: event.flags.rawValue,
                isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case _ where type.rawValue == systemDefinedEventType: mediaKeyDown(event)
        default: nil
        }
    let occurredAt = keyEvent == nil ? ContinuousClock.now : eventTime(event)
    let context = Unmanaged<HotkeyTapContext>.fromOpaque(userInfo).takeUnretainedValue()
    let consume = context.handle(type: type, event: keyEvent, occurredAt: occurredAt)
    return consume ? nil : Unmanaged.passUnretained(event)
}

/// NX_SYSDEFINED: media keys arrive as this event type, which CGEventType has no case for.
private let systemDefinedEventType: UInt32 = 14
/// NX_SUBTYPE_AUX_CONTROL_BUTTONS: the system-defined subtype of media keys.
private let auxControlButtonsSubtype: Int16 = 8

/// A media key press (volume, brightness …), so that holding Fn for one counts as using another key.
/// Only key-downs of NX_SUBTYPE_AUX_CONTROL_BUTTONS; the other system-defined events (aux mouse
/// buttons, power key …) are not keys the user combines with the trigger.
private func mediaKeyDown(_ event: CGEvent) -> KeyEvent? {
    guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .systemDefined,
        nsEvent.subtype.rawValue == auxControlButtonsSubtype
    else { return nil }
    let data = nsEvent.data1
    // data1: NX_KEYTYPE in the high 16 bits, key state in bits 8-15 (0xA down, 0xB up).
    guard (data & 0xFF00) >> 8 == 0xA, data & 0x1 == 0 else { return nil }
    return KeyEvent(kind: .mediaKeyDown, keyCode: UInt16(truncatingIfNeeded: (data & 0xFFFF_0000) >> 16), flags: 0)
}

/// When the key event happened, on the clock the dictation controller measures holds with.
///
/// The callback's own time can be later than the key event (when the main thread handled the tap,
/// a short tap whose release waited behind a slow audio engine start looked like a long hold).
/// NSEvent's timestamp shares its time base with `systemUptime`, which avoids CGEventTimestamp's
/// unit differences across architectures.
private func eventTime(_ event: CGEvent) -> ContinuousClock.Instant {
    let now = ContinuousClock.now
    guard let timestamp = NSEvent(cgEvent: event)?.timestamp, timestamp > 0 else { return now }
    let age = ProcessInfo.processInfo.systemUptime - timestamp
    // Anything outside this range means the timestamp is unusable; fall back to the callback time.
    guard age > 0, age < 10 else { return now }
    return now - .seconds(age)
}
