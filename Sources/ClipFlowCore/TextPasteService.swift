import AppKit
import ApplicationServices
import Carbon

public enum TextPasteError: LocalizedError {
    case permission, focusChanged, unsupported, inputChanged, clipboardChanged, eventCreation, cancelled
    public var errorDescription: String? {
        switch self {
        case .cancelled: return "快捷键接管设置或前台应用已变化，此任务已取消。"
        case .permission: return "尚无跨应用输入权限。请授权当前 ClipFlow App 后退出重开；热键注册成功不等于能够粘贴。"
        case .focusChanged: return "前台应用已改变，本条粘贴取消以免输入到其他应用。"
        case .unsupported: return "所选历史记录不可用，请刷新设置中的历史列表后重试。"
        case .inputChanged: return "分段输入期间输入环境已改变，已停止后续片段以免重复输入。"
        case .clipboardChanged: return "发送前检测到新复制，未发送临时内容且保留新剪贴板。"
        case .eventCreation: return "系统无法创建输入事件，未确认粘贴。"
        }
    }
}

public struct TextPasteOutcome: Sendable {
    public let path: String
    public let restoreSkipped: Bool
}

@MainActor
public final class TextPasteService {
    private let pasteboard: () -> NSPasteboard
    private let canPost: () -> Bool
    private let focusedPID: () -> pid_t?
    private let secureInput: () -> Bool
    private let sendEvent: (CGEvent) -> Void

    public convenience init() {
        self.init(pasteboard: { .general },
                  canPost: { AXIsProcessTrusted() && CGPreflightPostEventAccess() },
                  focusedPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                  secureInput: { IsSecureEventInputEnabled() },
                  sendEvent: { $0.post(tap: .cghidEventTap) })
    }

    // Tests use an isolated pasteboard and collect events without posting to other apps.
    init(pasteboard: @escaping () -> NSPasteboard, canPost: @escaping () -> Bool,
         focusedPID: @escaping () -> pid_t?, secureInput: @escaping () -> Bool,
         sendEvent: @escaping (CGEvent) -> Void) {
        self.pasteboard = pasteboard
        self.canPost = canPost
        self.focusedPID = focusedPID
        self.secureInput = secureInput
        self.sendEvent = sendEvent
    }

    /// Nil means text size or a long grapheme needs the fallback before any events are sent.
    public static func unicodeChunks(_ text: String) -> [[UniChar]]? {
        guard text.utf16.count <= 2048 else { return nil }
        var output: [[UniChar]] = []
        var chunk: [UniChar] = []
        for character in text {
            let units = Array(String(character).utf16)
            guard units.count <= 20 else { return nil }
            if chunk.count + units.count > 20 { output.append(chunk); chunk = [] }
            chunk.append(contentsOf: units)
        }
        if !chunk.isEmpty { output.append(chunk) }
        return output
    }

    public func paste(snapshot: PasteboardSnapshot, targetPID: pid_t, clipboardMode: Bool,
                      waitMilliseconds: Int = 150, keepOnClipboard: Bool = false, restoreClipboard: Bool = true, synchronizeClipboard: Bool = false,
                      expectedClipboardChangeCount: Int? = nil, previousClipboard: ClipboardBackup? = nil,
                      onVerifiedClipboard: (ClipboardBackup) -> Void = { _ in },
                      shouldContinue: () -> Bool = { true }, onBoardChange: @escaping (Int) -> Void) async throws -> TextPasteOutcome {
        guard shouldContinue() else { throw TextPasteError.cancelled }
        guard canPost() else { throw TextPasteError.permission }
        try checkFocus(targetPID)
        let board = pasteboard()
        let before = expectedClipboardChangeCount ?? board.changeCount
        let snapshot = try ClipboardMaterializer.prepare(snapshot)
        let text = snapshot.plainText
        // Explicit hotkeys use one normal paste command in secure fields. The
        // destination still decides whether paste is allowed. Never retry blindly.
        let direct = !clipboardMode && !keepOnClipboard && !snapshot.requiresSystemPaste && !secureInput()
        let chunks = direct ? text.flatMap(Self.unicodeChunks) : nil
        // Only callers requesting temporary system paste need a strict backup.
        // The app retains the selection for a subsequent physical Command+V.
        let restoreOriginal = chunks == nil && restoreClipboard && !keepOnClipboard
        let original = restoreOriginal ? try PasteboardSnapshot.capture(from: board) : nil
        let backup = original.map { ClipboardBackup(revision: before, snapshot: $0) } ?? previousClipboard
        guard board.changeCount == before else { throw TextPasteError.clipboardChanged }
        let revision = chunks == nil || synchronizeClipboard
            ? try ClipboardMaterializer.write(snapshot, to: board, previous: backup, onChange: onBoardChange)
            : nil
        if let revision { onVerifiedClipboard(ClipboardBackup(revision: revision, snapshot: snapshot)) }

        // A pasteboard provider may run the event loop during publication.
        // If a secure field became active, paste the verified selection once.
        if let chunks, revision == nil || !secureInput() {
            for (index, units) in chunks.enumerated() {
                guard shouldContinue() else { throw TextPasteError.cancelled }
                try checkFocus(targetPID)
                // Do not replay already delivered text if focus changes mid-stream.
                if (index > 0 || revision == nil) && secureInput() { throw TextPasteError.inputChanged }
                try post(units: units)
            }
            try await Task.sleep(nanoseconds: 5_000_000)
            return TextPasteOutcome(path: synchronizeClipboard ? "unicode+clipboard-retained; receipt unconfirmed" : "unicode; receipt unconfirmed",
                                    restoreSkipped: revision.map { board.changeCount != $0 } ?? false)
        }

        func restoreIfOwned() throws {
            if let original, board.changeCount == revision {
                _ = try original.write(to: board, onClaim: onBoardChange)
            }
        }
        do {
            try await Task.sleep(nanoseconds: 10_000_000)
            guard shouldContinue() else { throw TextPasteError.cancelled }
            try checkFocus(targetPID)
            guard board.changeCount == revision else { throw TextPasteError.clipboardChanged }
            let source = try Self.inputSource()
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { throw TextPasteError.eventCreation }
            down.flags = .maskCommand; up.flags = .maskCommand
            sendEvent(down)
            // Balance the pair before returning, even if settings change.
            try? await Task.sleep(nanoseconds: 8_000_000)
            sendEvent(up)
            let boundedWait = min(2000, max(10, waitMilliseconds))
            try await Task.sleep(nanoseconds: UInt64(boundedWait) * 1_000_000)
        } catch {
            try restoreIfOwned()
            throw error
        }
        let changed = board.changeCount != revision
        try restoreIfOwned()
        return TextPasteOutcome(path: restoreOriginal ? "clipboard; heuristic wait, receipt unconfirmed" : "clipboard-retained; receipt unconfirmed",
                                restoreSkipped: changed)
    }

    /// These events coexist with the user's physical Command+A/V. Explicitly
    /// permit local input during injection and disable the suppression interval.
    static func inputSource() throws -> CGEventSource {
        guard let source = CGEventSource(stateID: .privateState) else { throw TextPasteError.eventCreation }
        source.localEventsSuppressionInterval = 0
        let through: CGEventFilterMask = [.permitLocalKeyboardEvents, .permitLocalMouseEvents, .permitSystemDefinedEvents]
        source.setLocalEventsFilterDuringSuppressionState(through, state: .eventSuppressionStateSuppressionInterval)
        return source
    }

    private func checkFocus(_ pid: pid_t) throws {
        guard focusedPID() == pid else { throw TextPasteError.focusChanged }
    }

    /// A synthetic Unicode event has no physical A key. Some receivers ignore its
    /// Unicode string and retranslate the keycode against the held Command modifier.
    public static let unicodeVirtualKey: CGKeyCode = 0xFFFF
    static func unicodeEvents(_ units: [UniChar]) throws -> (CGEvent, CGEvent) {
        let source = try inputSource()
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: unicodeVirtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: unicodeVirtualKey, keyDown: false) else { throw TextPasteError.eventCreation }
        down.flags = []; up.flags = []
        units.withUnsafeBufferPointer { buffer in
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: buffer.baseAddress)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: buffer.baseAddress)
        }
        return (down, up)
    }
    private func post(units: [UniChar]) throws {
        let (down, up) = try Self.unicodeEvents(units)
        sendEvent(down); sendEvent(up)
    }
}
