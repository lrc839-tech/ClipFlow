import AppKit
import Testing
@testable import ClipFlowCore

@Suite(.serialized) @MainActor
struct ClipboardPublicationTests {
    @Test func selectionWithNoPayloadCannotClearPreviousClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = PasteboardSnapshot.text("保留已有内容")
        let revision = try original.write(to: board)
        let empty = PasteboardSnapshot(items: [])
        #expect(throws: TextPasteError.self) { try ClipboardMaterializer.prepare(empty) }
        #expect(throws: TextPasteError.self) {
            try ClipboardMaterializer.write(empty, to: board, onChange: { _ in Issue.record("Empty selection took ownership") })
        }
        #expect(throws: TextPasteError.self) { try ClipboardMaterializer.prepare(.text("")) }
        #expect(board.changeCount == revision)
        #expect(try PasteboardSnapshot.capture(from: board) == original)
    }

    @Test func identicalValidatedSelectionDoesNotClearOrReclaimClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let selection = PasteboardSnapshot.text("测试🙂")
        var withAlias = selection
        withAlias.items[0].representations["public.utf16-external-plain-text"] = try #require("测试🙂".data(using: .utf16))
        let originalCount = try withAlias.write(to: board)
        let backup = ClipboardBackup(revision: originalCount, snapshot: withAlias)
        let kept = try ClipboardMaterializer.write(selection, to: board, previous: backup) { _ in Issue.record("Unnecessary clipboard claim") }
        #expect(kept == originalCount && kept == board.changeCount)
        #expect(board.string(forType: .string) == "测试🙂")
    }

    @Test func unknownAdditionalTypeAtSameRevisionForcesPortableRewrite() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let selection = PasteboardSnapshot.text("选择")
        let original = try selection.write(to: board)
        let token = NSPasteboard.PasteboardType("org.chromium.internal.source-rfh-token")
        board.addTypes([token], owner: nil)
        board.setData(Data([7]), forType: token)
        #expect(board.changeCount == original)
        let written = try ClipboardMaterializer.write(selection, to: board,
            previous: .init(revision: original, snapshot: selection), onChange: { _ in })
        #expect(written != original)
        #expect(board.data(forType: token) == nil)
        #expect(board.string(forType: .string) == "选择")
    }

    @Test func amendedTextAtSameRevisionWinsOverCachedSelection() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let selection = PasteboardSnapshot.text("first value")
        let revision = try selection.write(to: board)
        board.setString("provider finished", forType: .string)
        #expect(board.changeCount == revision)
        #expect(throws: TextPasteError.self) {
            try ClipboardMaterializer.write(selection, to: board, previous: .init(revision: revision, snapshot: selection)) { _ in
                Issue.record("An amended copy was overwritten")
            }
        }
        #expect(board.string(forType: .string) == "provider finished")
    }

    @Test func staleBackupCannotReusePreviousOwnershipEvenWithSameText() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let selection = PasteboardSnapshot.text("same")
        let old = try selection.write(to: board)
        let external = try selection.write(to: board)
        let result = try ClipboardMaterializer.write(selection, to: board, previous: .init(revision: old, snapshot: selection), onChange: { _ in })
        #expect(result != external)
    }

    @Test func fileWithFilenameFallbackMustBeRewrittenBeforeReuse() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = URL(fileURLWithPath: "/tmp/report.docx")
        let selected = PasteboardSnapshot(items: [.init(representations: ["public.file-url": Data(url.absoluteString.utf8)])])
        var finder = selected
        finder.items[0].representations["public.utf8-plain-text"] = Data("report.docx".utf8)
        let original = try finder.write(to: board)
        let result = try ClipboardMaterializer.write(selected, to: board, previous: .init(revision: original, snapshot: finder), onChange: { _ in })
        #expect(result != original)
        #expect(board.string(forType: .string) == nil)
        #expect(board.data(forType: .fileURL) == Data(url.absoluteString.utf8))
    }

    @Test func transientPublishFailureStillLeavesSelectedContentForCommandV() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var attempts = 0
        let value = PasteboardSnapshot.text("selected")
        let result = try ClipboardMaterializer.publish(value, to: board, previous: nil, onChange: { _ in }) { selected, claim in
            attempts += 1
            if attempts == 1 {
                claim(board.clearContents())
                throw PasteboardSnapshotError.couldNotWrite
            }
            return try selected.write(to: board, onClaim: claim)
        }
        #expect(result == board.changeCount && attempts == 2)
        #expect(board.string(forType: .string) == "selected")
    }

    @Test func permanentPublishFailureRestoresPreviousMatchedRevision() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = PasteboardSnapshot.text("prior")
        let revision = try original.write(to: board)
        #expect(throws: PasteboardSnapshotError.self) {
            try ClipboardMaterializer.publish(.text("select"), to: board, previous: .init(revision: revision, snapshot: original),
                                              onChange: { _ in }) { _, claim in
                claim(board.clearContents())
                throw PasteboardSnapshotError.couldNotWrite
            }
        }
        #expect(board.string(forType: .string) == "prior")
    }

    @Test func concurrentCopyBetweenClaimAndWriteWinsEvenWhenRollbackAvailable() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = PasteboardSnapshot.text("prior")
        let revision = try original.write(to: board)
        let newer = PasteboardSnapshot.text("user copied")
        var claims = 0
        #expect(throws: TextPasteError.self) {
            try ClipboardMaterializer.write(.text("selected"), to: board, previous: .init(revision: revision, snapshot: original)) { _ in
                claims += 1
                _ = try? newer.write(to: board)
            }
        }
        #expect(claims == 1)
        #expect(try PasteboardSnapshot.capture(from: board) == newer)
    }

    @Test func unsupportedTextRefusesInvalidBytesAndURLOnlyPasteOffersText() throws {
        let broken = PasteboardSnapshot(items: [.init(representations: ["public.utf8-plain-text": Data([0x80])])])
        #expect(throws: TextPasteError.self) { try ClipboardMaterializer.prepare(broken) }
        let url = "https://example.org/page"
        let portable = try ClipboardMaterializer.prepare(.init(items: [.init(representations: ["public.url": Data(url.utf8)])]))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try ClipboardMaterializer.write(portable, to: board, onChange: { _ in })
        #expect(board.string(forType: .string) == url)
        #expect(board.data(forType: .URL) == Data(url.utf8))
        #expect(try ClipboardMaterializer.prepare(portable) == portable)
        #expect(portable.requiresSystemPaste)
    }

    @Test func GIFAlreadyVisibleInPreviewAlsoPublishesAStandardPasteableImage() throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<2 { for x in 0..<3 { bitmap.setColor(.red, atX: x, y: y) } }
        let gif = try #require(bitmap.representation(using: .gif, properties: [:]))
        let portable = try ClipboardMaterializer.prepare(.init(items: [.init(representations: ["com.compuserve.gif": gif])]))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try ClipboardMaterializer.write(portable, to: board, onChange: { _ in })
        #expect(board.data(forType: .init("com.compuserve.gif")) == gif)
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            let img = try #require(board.data(forType: type).flatMap(NSBitmapImageRep.init(data:)))
            #expect(img.pixelsWide == 3 && img.pixelsHigh == 2)
        }
    }

    @Test func webpageWithRealBodyAndBitmapKeepsEditableTextButImageTagAlonePastesAnImage() throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let html = Data("<div>正文</div><img src='data:image/png;base64,AA'>".utf8)
        let rich = try ClipboardMaterializer.prepare(.init(items: [.init(representations: ["public.png": png, "public.html": html])]))
        #expect(rich.plainText?.trimmingCharacters(in: .whitespacesAndNewlines) == "正文")
        #expect(rich.items[0].representations["public.html"] == html)
        #expect(rich.items[0].representations["public.png"] == png)
        let image = try ClipboardMaterializer.prepare(.init(items: [.init(representations: [
            "public.png": png, "public.html": Data("<img src='https://example.invalid/image.png'>".utf8),
            "public.utf8-plain-text": Data("photo.png".utf8)])]))
        #expect(image.plainText == nil)
        #expect(image.items[0].representations["public.html"] == nil)
        #expect(image.items[0].representations["public.png"] == png)
    }

    @Test func syntheticEventSourcePermitsImmediatePhysicalKeyboardInput() throws {
        let source = try TextPasteService.inputSource()
        #expect(source.localEventsSuppressionInterval == 0)
        #expect(source.getLocalEventsFilterDuringSuppressionState(.eventSuppressionStateSuppressionInterval).contains(.permitLocalKeyboardEvents))
    }
}
