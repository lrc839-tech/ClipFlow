import AppKit
import Testing
@testable import ClipFlowCore

@Suite(.serialized) @MainActor
struct CaptureRetryTests {
    @Test func emptyStringDoesNotTakeASlotAndLaterPayloadIsCaptured() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var now: TimeInterval = 0
        var captured: [String?] = []
        let monitor = ClipboardMonitor(pasteboard: board,
            onCapture: { snapshot, _ in captured.append(snapshot.plainText) },
            onDiagnostic: { _ in }, clock: { now })
        monitor.start()
        defer { monitor.stop() }
        let count = board.declareTypes([.string, .init("public.utf16-external-plain-text")], owner: nil)
        #expect(board.setString("", forType: .string))
        #expect(board.setData(Data([0xFE, 0xFF]), forType: .init("public.utf16-external-plain-text")))
        monitor.tick()
        #expect(captured.isEmpty)
        #expect(monitor.hasPendingUnavailableCopy)
        #expect(board.setString(" ", forType: .string))
        #expect(board.changeCount == count)
        now = 0.06
        monitor.tick()
        #expect(captured == [" "])
        #expect(!monitor.hasPendingUnavailableCopy)
    }

    @Test func retriesRetainOriginalItemPositionsAndSizeLimit() {
        let first: PasteboardItemSnapshot = .init(representations: ["public.png": Data([1, 2])])
        let second: PasteboardItemSnapshot = .init(representations: ["public.utf8-plain-text": Data([65])])
        let late = ClipboardCaptureResult(sourceItems: [nil, second],
            advertisedTypes: [], skipped: [:], needsRetry: true)
        #expect(late.retainingPriorItems([first, nil], maxBytes: 3) == [first, second])
        #expect(late.retainingPriorItems([first, nil], maxBytes: 1) == [nil, second])
    }

    @Test func redundantPreviewOnAnEarlyItemDoesNotDisplaceAnotherItemsContent() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = NSPasteboardItem(), second = NSPasteboardItem()
        let a = Data(repeating: 1, count: 20), b = Data(repeating: 2, count: 20)
        first.setData(a, forType: .png)
        first.setData(Data(repeating: 0, count: 70), forType: .tiff)
        second.setData(b, forType: .png)
        board.clearContents()
        #expect(board.writeObjects([first, second]))
        let capture = try PasteboardSnapshot.captureAvailable(from: board, maxBytes: 90)
        #expect(capture.snapshot.items.map { $0.representations["public.png"] } == [a, b])
        #expect(capture.skipped["public.tiff"] == "capacity")
    }

    @Test func inputMethodSyncMetadataDoesNotBecomeContent() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let raw = "com.bytedance.doubaoime.cross-device-clipboard.remote"
        let item = NSPasteboardItem()
        item.setString("网页复制", forType: .string)
        item.setData(Data([1]), forType: .init(raw))
        board.clearContents()
        #expect(board.writeObjects([item]))
        let captured = try PasteboardSnapshot.captureAvailable(from: board)
        #expect(captured.snapshot.plainText == "网页复制")
        #expect(captured.snapshot.items.first?.representations[raw] == nil)
        #expect(captured.skipped[raw] == "provider-or-transport")
    }
}
