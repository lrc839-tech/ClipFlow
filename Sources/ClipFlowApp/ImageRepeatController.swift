import AppKit
import Carbon
import ClipFlowCore

/// Briefly retain a history selection or a verified WeChat screenshot for a
/// local paste. Observation alone never publishes data.
@MainActor final class ImageRepeatController {
    private let selection = RepeatImageSelection()
    private let key = RepeatPasteKey()
    private let board = NSPasteboard.general
    private let allowsRecovery: () -> Bool
    private let isExcluded: (String) -> Bool
    private let onClaim: (Int) -> Void
    private let onRestored: (ClipboardBackup) -> Void
    private let onUnavailable: () -> Void
    private var timer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var sessionObserver: NSObjectProtocol?
    private var recovering = false
    private(set) var restorations = 0
    private(set) var weChatScreenshotsArmed = 0

    init(allowsRecovery: @escaping () -> Bool, isExcluded: @escaping (String) -> Bool,
         onClaim: @escaping (Int) -> Void, onRestored: @escaping (ClipboardBackup) -> Void,
         onUnavailable: @escaping () -> Void) {
        self.allowsRecovery = allowsRecovery
        self.isExcluded = isExcluded
        self.onClaim = onClaim
        self.onRestored = onRestored
        self.onUnavailable = onUnavailable
        key.onSystemDisabled = { [weak self] in self?.failed() }
        let center = NSWorkspace.shared.notificationCenter
        let resetSelection: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.reset() }
        }
        sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: resetSelection)
        sessionObserver = center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main, using: resetSelection)
    }

    deinit {
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let sessionObserver { NSWorkspace.shared.notificationCenter.removeObserver(sessionObserver) }
        timer?.invalidate()
    }

    func select(_ verified: ClipboardBackup) {
        reset()
        guard allowsRecovery(), !IsSecureEventInputEnabled() else { return }
        selection.armAsynchronously(verified)
        watchSelection()
    }

    func didCaptureExternal(_ captured: ClipboardBackup, advertisedTypes: [String]) {
        // The screenshot shortcut works even when WeChat is in the background.
        // Its clipboard marker identifies the source more reliably than focus.
        guard advertisedTypes.contains(RepeatImageSelection.weChatScreenshotType) else { return }
        reset()
        guard allowsRecovery(), !IsSecureEventInputEnabled(), !isExcluded("com.tencent.xinWeChat"),
              selection.armWeChatScreenshot(captured, advertisedTypes: advertisedTypes, on: board) else { return }
        weChatScreenshotsArmed += 1
        watchSelection()
    }

    private func watchSelection() {
        guard selection.isArmed else { return }
        let timer = Timer(timeInterval: 0.075, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    func reset() {
        selection.reset()
        timer?.invalidate()
        timer = nil
        key.disarm()
    }

    func refresh() {
        guard timer != nil, !recovering else { return }
        guard allowsRecovery(), selection.isArmed, !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              !isExcluded(id), !Self.isRemoteSession(id) else { reset(); return }

        let emptyAndStable = selection.observe(board)
        guard selection.isArmed else { reset(); return }
        // Settings may be the source of the explicit selection. Wait for the
        // user to switch to a destination before attaching its temporary key.
        guard emptyAndStable, app.processIdentifier != getpid(), let expires = selection.expiresAt
        else { key.disarm(); return }

        let pid = app.processIdentifier
        if key.armedTargetPID != pid,
           !key.arm(targetPID: pid, until: expires, onPaste: { [weak self] in self?.restore(for: pid) }) {
            failed()
        }
    }

    private func restore(for pid: pid_t) {
        guard !recovering, allowsRecovery(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid,
              let id = app.bundleIdentifier, !isExcluded(id), !Self.isRemoteSession(id),
              AXIsProcessTrusted(), CGPreflightPostEventAccess() else { reset(); return }
        recovering = true
        defer { recovering = false }
        let emptyRevision = board.changeCount
        guard let image = selection.candidate(on: board), board.changeCount == emptyRevision
        else { reset(); return }
        do {
            let written = try image.write(to: board, onlyIfEmptyAt: emptyRevision, onClaim: onClaim)
            try ClipboardMaterializer.verify(image, on: board, revision: written)
            selection.didRestore(revision: written)
            restorations += 1
            let backup = ClipboardBackup(revision: written, snapshot: image)
            // Return the native event before refreshing any UI or diagnostic file.
            DispatchQueue.main.async { [weak self] in self?.onRestored(backup) }
        } catch {
            reset()
        }
    }

    private func failed() {
        reset()
        onUnavailable()
    }

    private static func isRemoteSession(_ id: String) -> Bool {
        let bundle = id.lowercased()
        return bundle == "com.apple.loginwindow" || bundle == "com.apple.securityagent"
            || bundle == "com.youqu.todesk.mac" || bundle.hasPrefix("com.youqu.todesk.")
    }
}
