import AppKit
import CSQLite
import Testing
@testable import ClipFlowCore

struct ClipboardBridgeIdentityTests {
    private let rtf = Data(#"{\rtf1 same}"#.utf8)

    private func bridged(with attachment: Data? = nil) throws -> PasteboardSnapshot {
        var files = ["TXT.rtf": FileWrapper(regularFileWithContents: rtf)]
        if let attachment { files["image.png"] = FileWrapper(regularFileWithContents: attachment) }
        let data = try #require(FileWrapper(directoryWithFileWrappers: files).serializedRepresentation)
        var result = original
        result.items[0].representations["com.apple.flat-rtfd"] = data
        result.items[0].representations["com.bytedance.doubaoime.cross-device-clipboard.remote"] = Data("remote update".utf8)
        return result
    }

    private var original: PasteboardSnapshot {
        .init(items: [.init(representations: [
            "public.html": Data("<p>same</p>".utf8),
            "public.rtf": rtf,
            "public.utf8-plain-text": Data("same".utf8),
        ])])
    }

    @Test func textOnlyRTFDEchoReusesIDAndPromotesRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let saved = try await store.record(snapshot: original)
        let other = try await store.record(snapshot: .text("other"))
        let repeated = try await store.record(snapshot: bridged())
        #expect(repeated.id == saved.id)
        #expect(try await store.newestIDs(limit: 12) == [saved.id, other.id])
        #expect(try await store.load(id: saved.id).first?.snapshot == repeated.snapshot)
    }

    @Test func attachmentDocumentsAndDifferentLinksStayDistinct() throws {
        let first = try bridged(with: Data([1]))
        let second = try bridged(with: Data([2]))
        #expect(original.contentIdentity != first.contentIdentity)
        #expect(first.contentIdentity != second.contentIdentity)
        // Two rich selections can publish identical image previews but different URLs.
        let onePixel = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .png, properties: [:]))
        func linked(_ url: String) -> PasteboardSnapshot {
            .init(items: [.init(representations: ["public.html": Data("<a href='\(url)'>same</a>".utf8), "public.png": onePixel])])
        }
        #expect(linked("https://example.com/one").contentIdentity != linked("https://example.com/two").contentIdentity)
    }

    @Test func previousBridgeKeysMergeWithRecoverableFixedBindingsAndBackup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let first = try await store.record(snapshot: original)
        // Seed the two valid archive rows with the distinct content keys v5 used.
        var db: OpaquePointer?
        let path = directory.appendingPathComponent("history.sqlite3").path
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "UPDATE history SET content_key='legacy'", nil, nil, nil) == SQLITE_OK)
        let second = try await store.record(snapshot: bridged())
        #expect(first.id != second.id)
        let keys = """
            UPDATE history SET content_key=CASE WHEN id='\(first.id.uuidString)'
                THEN '\(original.contentIdentity)' ELSE 'bridge-v1' END
            """
        #expect(sqlite3_exec(db, keys, nil, nil, nil) == SQLITE_OK)
        let protected = Set([first.id, second.id])
        let aliases = try await store.consolidateDuplicates(protecting: protected)
        #expect(aliases == [first.id: second.id])
        #expect(try await store.newestIDs(limit: 12) == [second.id])
        let backups = directory.appendingPathComponent("DeduplicationBackups")
        #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).count == 1)
        let reopened = try HistoryStore(directory: directory)
        #expect(try await reopened.consolidateDuplicates(protecting: protected) == aliases)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).count == 1)
    }
}
