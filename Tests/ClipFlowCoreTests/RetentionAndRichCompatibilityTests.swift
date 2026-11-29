import AppKit
import Testing
import CSQLite
@testable import ClipFlowCore

@Suite(.serialized) @MainActor struct RetentionAndRichCompatibilityTests {
    @Test func capProtectsFixedRecordsAndBacksUpBeforeRemovingOldHistory() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store=try HistoryStore(directory:dir); var ids:[UUID]=[]
        for index in 0..<105 { ids.append(try await store.record(snapshot:.text("fixture \(index)")).id) }
        #expect(try await store.enforceLimit(0,protecting:[]) == 0)
        #expect(try await store.enforceLimit(100,protecting:[ids[0]],backup:true) == 5)
        let remaining=try await store.newestIDs(limit:110)
        #expect(remaining.count == 100); #expect(remaining.contains(ids[0]))
        #expect(!remaining.contains(ids[1])); #expect(remaining.first == ids.last)
        let files=try FileManager.default.contentsOfDirectory(at:dir.appendingPathComponent("RetentionBackups"),includingPropertiesForKeys:nil)
        let backup=try #require(files.first); var db:OpaquePointer?
        #expect(sqlite3_open_v2(backup.path,&db,SQLITE_OPEN_READONLY,nil)==SQLITE_OK)
        defer { sqlite3_close(db) }; var statement:OpaquePointer?
        #expect(sqlite3_prepare_v2(db,"SELECT COUNT(*) FROM history",-1,&statement,nil)==SQLITE_OK)
        defer { sqlite3_finalize(statement) }; #expect(sqlite3_step(statement)==SQLITE_ROW)
        #expect(sqlite3_column_int(statement,0)==105)
        #expect(try await store.enforceLimit(100,protecting:[ids[0]]) == 0)
        await #expect(throws: HistoryStoreError.self) { try await store.enforceLimit(99,protecting:[]) }
    }
    @Test func richCompositeContainsTextAndImagePixelsAndDoesNotChangeOriginal() throws {
        let bitmap=try #require(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:100,pixelsHigh:60,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        for y in 0..<60 { for x in 0..<100 { bitmap.setColor(NSColor(deviceRed:1,green:0,blue:0,alpha:1),atX:x,y:y) } }
        let png=try #require(bitmap.representation(using:.png,properties:[:]))
        let attachment=NSTextAttachment(); attachment.fileWrapper=FileWrapper(regularFileWithContents:png); attachment.fileWrapper?.preferredFilename="fixture.png"
        let text=NSMutableAttributedString(string:"START 图文测试\n",attributes:[.foregroundColor:NSColor.black,.font:NSFont.systemFont(ofSize:18)])
        text.append(NSAttributedString(attachment:attachment)); text.append(NSAttributedString(string:"\nEND"))
        let rtfd=try #require(text.rtfd(from:NSRange(location:0,length:text.length),documentAttributes:[:]))
        let original=PasteboardSnapshot(items:[.init(representations:[NSPasteboard.PasteboardType.rtfd.rawValue:rtfd])]);let hash=original.fingerprint
        let rendered=try RichPasteCompatibility.imageSnapshot(original)
        #expect(rendered.contentKind=="image"); #expect(rendered.plainText==nil); #expect(original.fingerprint==hash)
        let renderedPNG=try #require(rendered.items[0].representations["public.png"])
        let result=try #require(NSBitmapImageRep(data:renderedPNG))
        #expect(result.pixelsWide==900); #expect(result.pixelsHigh>100)
        var red=0,black=0
        for y in stride(from:0,to:result.pixelsHigh,by:2) { for x in stride(from:0,to:result.pixelsWide,by:2) {
            if let c=result.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB) {
                if c.redComponent>0.8 && c.greenComponent<0.2 { red += 1 }
                if c.redComponent<0.2 && c.greenComponent<0.2 && c.blueComponent<0.2 { black += 1 }
            }
        } }
        #expect(red>100); #expect(black>10)
        let board=NSPasteboard.withUniqueName();defer { board.releaseGlobally() }
        try rendered.write(to:board); #expect(NSImage(pasteboard:board) != nil)
    }
}
