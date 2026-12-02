import AppKit
@preconcurrency import CoreFoundation
import Carbon

/// A short-lived, per-process filter for an explicitly selected image whose
/// pasteboard was cleared. It passes every event through, including ⌘V.
/// Paste work supplied by the caller must use pre-materialized data and must
/// finish synchronously, before the receiving app processes the original key.
@MainActor
public final class RepeatPasteKey {
    public private(set) var armedTargetPID: pid_t?
    public var onSystemDisabled: (() -> Void)?

    private final class Subscription: Sendable {
        let deadline: TimeInterval
        let earliestEvent = DispatchTime.now().uptimeNanoseconds
        let owner: @MainActor @Sendable () -> RepeatPasteKey?

        init(owner: RepeatPasteKey, deadline: TimeInterval) {
            self.owner = { [weak owner] in owner }
            self.deadline = deadline
        }

        func filter(_ type: CGEventType, _ event: CGEvent) {
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                DispatchQueue.main.async { self.owner()?.end(self, disabled: true) }
                return
            }
            guard type == .keyDown, RepeatPasteKey.isUnmodifiedPaste(event),
                  event.timestamp >= earliestEvent, RepeatPasteKey.isSystemKeyboardSource(event) else { return }

            // Ordinary keys never visit the main queue. Even a matching key
            // cannot be stranded if another app's delayed pasteboard provider
            // is blocking AppKit. Abandon a late callback before changing the board.
            let startBy = min(deadline, ProcessInfo.processInfo.systemUptime + 0.070)
            let replied = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                defer { replied.signal() }
                guard ProcessInfo.processInfo.systemUptime < startBy else { return }
                self.owner()?.deliver(self)
            }
            _ = replied.wait(timeout: .now() + .milliseconds(200))
        }
    }

    private var subscription: Subscription?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pendingPaste: (() -> Void)?

    public init() {}

    /// The deadline is absolute system uptime. Repeated calls for the same
    /// target and deadline keep the original tap and do not extend its life.
    @discardableResult
    public func arm(targetPID: pid_t, until: TimeInterval, onPaste: @escaping () -> Void) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard targetPID > 0, until > now, until - now <= 60, !IsSecureEventInputEnabled() else {
            disarm()
            return false
        }
        if armedTargetPID == targetPID, subscription?.deadline == until, pendingPaste != nil { return true }
        disarm()
        let active = Subscription(owner: self, deadline: until)
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        // Only key-downs already routed to this one application reach the filter.
        guard let port = CGEvent.tapCreateForPid(pid: targetPID, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
                if let context {
                    let active = Unmanaged<Subscription>.fromOpaque(context).takeUnretainedValue()
                    active.filter(type, event)
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(active).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        armedTargetPID = targetPID
        pendingPaste = onPaste
        subscription = active
        tap = port
        runLoopSource = source
        CGEvent.tapEnable(tap: port, enable: true)
        guard CGEvent.tapIsEnabled(tap: port) else { disarm(); return false }

        // This worker exists only for the per-target empty-board window. The
        // strong capture keeps the C callback context alive through invalidation.
        Thread.detachNewThread {
            Thread.current.name = "ClipFlow.RepeatPasteKey"
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
            let remaining = until - ProcessInfo.processInfo.systemUptime
            if remaining > 0, CFMachPortIsValid(port) {
                CFRunLoopRunInMode(.defaultMode, remaining, false)
            }
            CFRunLoopSourceInvalidate(source)
            CFMachPortInvalidate(port)
            DispatchQueue.main.async { active.owner()?.end(active, disabled: false) }
        }
        return true
    }

    public func disarm() {
        pendingPaste = nil
        armedTargetPID = nil
        if let tap { CFMachPortInvalidate(tap) }
        if let runLoopSource { CFRunLoopSourceInvalidate(runLoopSource) }
        tap = nil
        runLoopSource = nil
        subscription = nil
    }

    deinit {
        if let tap { CFMachPortInvalidate(tap) }
        if let runLoopSource { CFRunLoopSourceInvalidate(runLoopSource) }
    }

    private func end(_ active: Subscription, disabled: Bool) {
        guard active === subscription else { return }
        disarm()
        if disabled { onSystemDisabled?() }
    }

    private func deliver(_ active: Subscription) {
        guard active === subscription, let action = pendingPaste else { return }
        guard !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == armedTargetPID else {
            disarm()
            return
        }
        // Nested run loops must never consume the same request twice.
        pendingPaste = nil
        action()
        DispatchQueue.main.async { [weak self] in self?.end(active, disabled: false) }
    }

    nonisolated static func isUnmodifiedPaste(_ event: CGEvent) -> Bool {
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate,
                                       .maskShift, .maskSecondaryFn, .maskHelp, .maskNumericPad]
        return event.flags.intersection(modifiers) == .maskCommand
            && event.getIntegerValueField(.keyboardEventKeycode) == kVK_ANSI_V
            && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
    }

    /// Some system events report PID 0, others WindowServer. A synthetic ⌘V
    /// posted by this app or another normal process must never trigger recovery.
    nonisolated static func isSystemKeyboardSource(_ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.eventSourceStateID) == CGEventSourceStateID.hidSystemState.rawValue else { return false }
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        if pid == 0 { return true }
        guard let sourcePID = pid_t(exactly: pid), sourcePID > 0, sourcePID != getpid() else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(sourcePID, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(cString: buffer)
        return path.hasPrefix("/System/Library/") && path.hasSuffix("/WindowServer")
    }
}
