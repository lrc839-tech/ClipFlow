import AppKit
import ApplicationServices
import Carbon

public enum TextPasteError: LocalizedError {
    case permission, focusChanged, unsupported, secureInput, clipboardChanged, eventCreation, cancelled
    public var errorDescription: String? {
        switch self {
        case .cancelled: return "快捷键接管设置或前台应用已变化，此任务已取消。"
        case .permission: return "尚无跨应用输入权限。请授权当前 ClipFlow App 后退出重开；热键注册成功不等于能够粘贴。"
        case .focusChanged: return "前台应用已改变，本条粘贴取消以免输入到其他应用。"
        case .unsupported: return "所选历史记录不可用，请刷新设置中的历史列表后重试。"
        case .secureInput: return "系统安全输入已启用，已停止模拟输入。请离开密码等安全输入区域。"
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
    public init() {}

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
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw TextPasteError.permission }
        guard !IsSecureEventInputEnabled() else { throw TextPasteError.secureInput }
        try checkFocus(targetPID)
        let board = NSPasteboard.general
        let before = expectedClipboardChangeCount ?? board.changeCount
        let snapshot = try ClipboardMaterializer.prepare(snapshot)
        let text = snapshot.plainText
        let chunks = !clipboardMode && !keepOnClipboard && !snapshot.requiresSystemPaste ? text.flatMap(Self.unicodeChunks) : nil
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

        if let chunks {
            for units in chunks {
                guard shouldContinue() else { throw TextPasteError.cancelled }
                try checkFocus(targetPID)
                guard !IsSecureEventInputEnabled() else { throw TextPasteError.secureInput }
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
            guard !IsSecureEventInputEnabled() else { throw TextPasteError.secureInput }
            guard board.changeCount == revision else { throw TextPasteError.clipboardChanged }
            let source = try Self.inputSource()
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { throw TextPasteError.eventCreation }
            down.flags = .maskCommand; up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            // Balance the pair before returning, even if settings change.
            try? await Task.sleep(nanoseconds: 8_000_000)
            up.post(tap: .cghidEventTap)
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
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw TextPasteError.focusChanged }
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
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
    }
}
