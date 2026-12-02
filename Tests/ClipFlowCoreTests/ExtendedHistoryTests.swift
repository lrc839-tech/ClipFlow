import AppKit
import Testing
import CSQLite
@testable import ClipFlowCore

struct ExtendedHistoryTests {
    @Test func dateAndTextFiltersKeepPageTotalsAndClampPastLastPage() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try HistoryStore(directory: folder)
        for index in 0..<45 {
            _ = try await store.record(snapshot: .text("entry \(index)"))
        }
        try sql(folder, "UPDATE history SET copied_at = sort_index * 10")
        let page = try await store.summaryPage(from: 100, until: 320)
        #expect(page.total == 22)
        #expect(page.rows.count == 20)
        #expect(page.rows.first?.copiedAt == 310)
        let last = try await store.summaryPage(query: "entry", kind: "text", offset: 80,
                                               from: 100, until: 320)
        #expect(last.offset == 20)
        #expect(last.total == 22)
        #expect(last.rows.map(\.copiedAt) == [110, 100])
        let empty = try await store.summaryPage(query: "missing", offset: 20)
        #expect(empty.rows.isEmpty && empty.total == 0 && empty.offset == 0)
    }

    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func sql(_ directory: URL, _ text: String) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(directory.appendingPathComponent("history.sqlite3").path,&db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db,text,nil,nil,nil) == SQLITE_OK)
    }
    @Test func movingToFrontUsesOrdinaryOrderAndNewCopiesPushItDown() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let store = try HistoryStore(directory:dir)
        let a = try await store.record(snapshot:.text("A"))
        let b = try await store.record(snapshot:.text("B"))
        let originalDate = try await store.load(id:a.id).first?.copiedAt
        try await store.moveToFront(id:a.id)
        #expect(try await store.load().map(\.id) == [a.id,b.id])
        let c = try await store.record(snapshot:.text("C"))
        #expect(try await store.load().map(\.id) == [c.id,a.id,b.id])
        _ = try await store.record(snapshot:.text("B"))
        #expect(try await store.load().map(\.id) == [b.id,c.id,a.id])
        try await store.moveToFront(id:c.id)
        #expect(try await store.load(limit:2).map(\.id) == [c.id,b.id])
        let reopened = try HistoryStore(directory:dir)
        #expect(try await reopened.load().map(\.id) == [c.id,b.id,a.id])
        #expect(try await reopened.pinnedIDs().isEmpty)
        #expect(try await reopened.load(id:a.id).first?.copiedAt == originalDate)
        #expect(try await reopened.load(id:a.id).first?.fingerprint == a.fingerprint)
        #expect(try await reopened.stats().recordCount == 3)
    }
    @Test func versionTwoPinsMigrateInDisplayedOrderThenYieldToNewCopies() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let store = try HistoryStore(directory:dir)
        let a = try await store.record(snapshot:.text("A"))
        let b = try await store.record(snapshot:.text("B"))
        let c = try await store.record(snapshot:.text("C"))
        let originalDate = try await store.load(id:a.id).first?.copiedAt
        try sql(dir,"UPDATE history SET pinned_rank=2 WHERE id='\(a.id.uuidString)'; UPDATE history SET pinned_rank=1 WHERE id='\(b.id.uuidString)'; DROP INDEX history_content_key; ALTER TABLE history DROP COLUMN content_key; DROP TABLE prepared_history; PRAGMA user_version=2")
        let migrated = try HistoryStore(directory:dir)
        #expect(try await migrated.load().map(\.id) == [a.id,b.id,c.id])
        #expect(try await migrated.pinnedIDs().isEmpty)
        let d = try await migrated.record(snapshot:.text("D"))
        #expect(try await migrated.load().map(\.id) == [d.id,a.id,b.id,c.id])
        #expect(try await migrated.load(id:a.id).first?.copiedAt == originalDate)
    }
    @Test func versionOneMigratesAndSummarySearchFindsOlderRecords() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let store = try HistoryStore(directory:dir)
        let old = try await store.record(snapshot:.text("older searchable 中文"))
        for index in 0..<20 { _ = try await store.record(snapshot:.text("entry \(index)")) }
        try sql(dir,"DROP INDEX history_content_key; ALTER TABLE history DROP COLUMN content_key; DROP TABLE prepared_history; ALTER TABLE history DROP COLUMN pinned_rank; PRAGMA user_version=1")
        let migrated = try HistoryStore(directory:dir)
        #expect(try await migrated.load().count == 21)
        #expect(try await migrated.summaries(query:"searchable").map(\.id) == [old.id])
        #expect(try await migrated.load(limit:1,id:old.id).first?.snapshot.plainText == "older searchable 中文")
        #expect(try await migrated.summaries(offset:20,limit:50).count == 1)
    }
    @Test func imagesPDFFilesAndPrivateFormatsPersistWithAllItems() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let store = try HistoryStore(directory:dir)
        for (type,kind) in [("public.png","image"),("public.tiff","image"),("public.jpeg","image"),("com.adobe.pdf","pdf"),("public.html","rich"),("org.example.private","custom")] {
            let snapshot = PasteboardSnapshot(items:[.init(representations:[type:Data([0,255,1])])])
            let row = try await store.record(snapshot:snapshot)
            #expect(try await store.load(limit:1,id:row.id).first?.snapshot == snapshot)
            #expect(try await store.summaries(kind:kind).contains { $0.id == row.id })
            #expect(snapshot.requiresSystemPaste)
        }
        let file = dir.appendingPathComponent("source.txt"); try Data("fixture".utf8).write(to:file)
        let snap = PasteboardSnapshot(items:[.init(representations:["public.file-url":Data(file.absoluteString.utf8)])])
        try snap.validateFileReferences()
        let row = try await store.record(snapshot:snap)
        #expect(try await store.summaries(query:"source.txt").first?.id == row.id)
        try FileManager.default.removeItem(at:file)
        #expect(throws:FileReferenceError.self) { try snap.validateFileReferences() }
    }
}

struct MarkdownTests {
    @Test func markdownBytesAndPlainTextFallbackArePreserved() throws {
        let source = "# 标题\n\n- 条目\n\n```swift\nlet x = 1\n```\n[链接](https://example.com)\n"
        let snapshot = PasteboardSnapshot(items:[.init(representations:["net.daringfireball.markdown":Data(source.utf8)])])
        #expect(snapshot.contentKind == "markdown")
        #expect(snapshot.plainText == source)
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        try snapshot.forSystemPaste.write(to:board)
        let capture = try PasteboardSnapshot.capture(from:board)
        #expect(capture.items[0].representations["net.daringfireball.markdown"] == Data(source.utf8))
        #expect(board.string(forType:.string) == source)
        #expect(PasteboardSnapshot.text(source).plainText == source)
    }
}

struct SummaryUnicodeTests {
    @Test func truncatedUnicodeSummaryRemainsSearchable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try HistoryStore(directory:dir)
        let source = String(repeating:"中文",count:1000)
        let row = try await store.record(snapshot:.text(source))
        #expect(try await store.summaries(query:"中文").first?.id == row.id)
        #expect(try await store.load(limit:1,id:row.id).first?.snapshot.plainText == source)
    }
}

struct FilePasteCompatibilityTests {
    @Test func outgoingFilesRetainTwoOrderedReferences() throws {
        let urls = [URL(fileURLWithPath:"/tmp/alpha.txt"),URL(fileURLWithPath:"/tmp/beta.txt")]
        let snapshot = PasteboardSnapshot(items:urls.map { .init(representations:["public.file-url":Data($0.absoluteString.utf8)]) })
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        try snapshot.forSystemPaste.write(to:board)
        #expect(board.pasteboardItems?.count == 2)
        #expect((board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL]) == urls)
    }
}
