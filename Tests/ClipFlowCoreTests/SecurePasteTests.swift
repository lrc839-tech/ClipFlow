import AppKit
import Carbon
import Testing
@testable import ClipFlowCore

@Suite(.serialized) @MainActor
struct SecurePasteTests {
    @Test(arguments: [false, true])
    func secureInputUsesOnePasteAndRetainsSelection(clipboardMode: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sample = String(repeating: "Demo-123🙂", count: 5)
        var events = [CGEvent]()
        let service = TextPasteService(pasteboard: { board }, canPost: { true }, focusedPID: { 41 },
                                       secureInput: { true }, sendEvent: { events.append($0) })
        let result = try await service.paste(snapshot: .text(sample), targetPID: 41,
            clipboardMode: clipboardMode, waitMilliseconds: 10, restoreClipboard: false,
            synchronizeClipboard: true, onBoardChange: { _ in })
        #expect(result.path.hasPrefix("clipboard-retained"))
        #expect(board.string(forType: .string) == sample)
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        for event in events {
            #expect(event.flags.contains(.maskCommand))
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_V))
        }
    }

    @Test func directTextStillUsesFastPath() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var events = [CGEvent]()
        let service = TextPasteService(pasteboard: { board }, canPost: { true }, focusedPID: { 41 },
                                       secureInput: { false }, sendEvent: { events.append($0) })
        let result = try await service.paste(snapshot: .text("Demo"), targetPID: 41,
            clipboardMode: false, restoreClipboard: false, synchronizeClipboard: true, onBoardChange: { _ in })
        #expect(result.path.hasPrefix("unicode+clipboard"))
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        #expect(events.allSatisfy { !$0.flags.contains(.maskCommand) })
        #expect(board.string(forType: .string) == "Demo")
    }

    @Test func secureModeStartingDuringPublicationUsesVerifiedClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var secure = false
        var events = [CGEvent]()
        let service = TextPasteService(pasteboard: { board }, canPost: { true }, focusedPID: { 41 },
                                       secureInput: { secure }, sendEvent: { events.append($0) })
        _ = try await service.paste(snapshot: .text("Demo"), targetPID: 41,
            clipboardMode: false, waitMilliseconds: 10, restoreClipboard: false,
            synchronizeClipboard: true, onVerifiedClipboard: { _ in secure = true }, onBoardChange: { _ in })
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        #expect(events.allSatisfy { $0.flags.contains(.maskCommand) })
        #expect(board.string(forType: .string) == "Demo")
    }

    @Test func focusChangeBeforePasteCancelsCommand() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var pid: pid_t = 41
        let service = TextPasteService(pasteboard: { board }, canPost: { true }, focusedPID: { pid },
                                       secureInput: { true }, sendEvent: { _ in Issue.record("unexpected event") })
        do {
            _ = try await service.paste(snapshot: .text("Demo"), targetPID: 41,
                clipboardMode: false, restoreClipboard: false, synchronizeClipboard: true,
                onBoardChange: { _ in pid = 42 })
            Issue.record("expected focus change")
        } catch TextPasteError.focusChanged {}
    }
}
