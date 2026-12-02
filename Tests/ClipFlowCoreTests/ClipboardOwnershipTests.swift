import AppKit
import Testing
@testable import ClipFlowCore

@Suite(.serialized) @MainActor
struct ClipboardOwnershipTests {
    @Test func guardedRepasteLeavesLateDataAndNewOwnershipUntouched() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = PasteboardSnapshot(items: [.init(representations: ["public.png": Data([1, 2, 3])])])
        let empty = board.declareTypes([], owner: nil)
        #expect(board.addTypes([.string], owner: nil) == empty)
        #expect(board.setString("new content", forType: .string))
        #expect(throws: PasteboardSnapshotError.self) {
            try image.write(to: board, onlyIfEmptyAt: empty)
        }
        #expect(board.string(forType: .string) == "new content")
        let laterEmpty = board.clearContents()
        #expect(throws: PasteboardSnapshotError.self) {
            try image.write(to: board, onlyIfEmptyAt: empty)
        }
        #expect(board.changeCount == laterEmpty)
        #expect(board.types?.isEmpty == true)
        let written = try image.write(to: board, onlyIfEmptyAt: laterEmpty)
        try ClipboardMaterializer.verify(image, on: board, revision: written)
    }

    @Test func externalClearIsVisibleEvenWithNoCapturablePayload() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board, onCapture: { _, _ in }, onDiagnostic: { _ in })
        var observed: [Int] = []
        monitor.onExternalRevision = { observed.append($0) }
        monitor.start()
        defer { monitor.stop() }

        let snapshot = PasteboardSnapshot.text("selected")
        let before = monitor.externalGeneration
        let own = try ClipboardMaterializer.write(snapshot, to: board, onChange: monitor.suppress)
        monitor.rememberVerifiedClipboard(.init(revision: own, snapshot: snapshot))
        monitor.tick()
        #expect(monitor.externalGeneration == before)
        #expect(monitor.rollbackCandidate?.revision == own)

        let cleared = board.clearContents()
        monitor.tick()
        #expect(observed == [cleared])
        #expect(monitor.rollbackCandidate == nil)
        #expect(monitor.externalGeneration == before + 1)
        #expect(monitor.recentCaptures.last?["outcome"] == "empty-board")
        #expect(board.types?.isEmpty != false)
    }

    @Test func skippedAndConcealedDataNeverBecomeRollbackCandidates() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board, onCapture: { _, _ in }, onDiagnostic: { _ in })
        monitor.start()
        defer { monitor.stop() }

        let complete = try PasteboardSnapshot.text("complete").write(to: board)
        monitor.tick()
        #expect(monitor.rollbackCandidate?.revision == complete)
        for type in ["org.chromium.internal.source-rfh-token", "org.nspasteboard.ConcealedType"] {
            let item = NSPasteboardItem()
            item.setString("fixture", forType: .string)
            item.setData(Data([1]), forType: .init(type))
            board.clearContents()
            #expect(board.writeObjects([item]))
            monitor.tick()
            #expect(monitor.rollbackCandidate == nil)
        }
    }
}
