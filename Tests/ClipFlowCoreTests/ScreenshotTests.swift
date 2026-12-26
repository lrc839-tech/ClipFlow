import AppKit
import Carbon
import Testing
@testable import ClipFlowCore

@Suite(.serialized) @MainActor struct ScreenshotTests {
    @Test func shortcuts() {
        #expect(CaptureShortcut.standard.key == UInt32(kVK_ANSI_A))
        #expect(CaptureShortcut.standard.flags == UInt32(optionKey))
        #expect(CaptureShortcut("2:Z")?.key == UInt32(kVK_ANSI_Z))
        #expect(CaptureShortcut("3:C") == nil)
        for invalid in ["","9:A","-1:A","0:AA","0:1","0:界","0:a"] {
            #expect(CaptureShortcut(invalid) == nil)
        }
    }
    @Test func selection() {
        let bounds = CGRect(x:0,y:0,width:500,height:300)
        let inner = CGRect(x:20,y:50,width:120,height:30)
        let window = CGRect(x:-100,y:20,width:400,height:200)
        #expect(Screenshot.suggested(at:CGPoint(x:30,y:60),bounds:bounds,candidates:[inner,window]) == inner)
        #expect(Screenshot.suggested(at:CGPoint(x:30,y:100),bounds:bounds,candidates:[inner,window]) == window.intersection(bounds))
        #expect(Screenshot.suggested(at:CGPoint(x:499,y:299),bounds:bounds,candidates:[inner,window]) == bounds)
        #expect(Screenshot.rect(CGPoint(x:140,y:80),CGPoint(x:20,y:50)) == inner)
        #expect(Screenshot.pixels(inner,canvas:bounds.size,image:CGSize(width:1000,height:600)) == CGRect(x:40,y:440,width:240,height:60))
        #expect(Screenshot.pixels(.zero,canvas:bounds.size,image:bounds.size).isNull)
    }
    private func fixture() throws -> CGImage {
        let ctx = try #require(CGContext(data:nil,width:900,height:400,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x:0,y:0,width:900,height:400))
        ctx.setFillColor(NSColor.blue.cgColor)
        ctx.fill(CGRect(x:0,y:0,width:900,height:100))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
        ("截图文字  MAC 2026" as NSString).draw(at:CGPoint(x:60,y:225),
          withAttributes:[.font:NSFont.systemFont(ofSize:65),.foregroundColor:NSColor.black])
        return try #require(ctx.makeImage())
    }
    @Test func annotationsAndCrop() throws {
        let src = try fixture()
        let crop = CGRect(x:40,y:5,width:150,height:40)
        let size = CGSize(width:450,height:200)
        let plain = try #require(Screenshot.render(src,canvas:size,selection:crop,marks:[]))
        let marked = try #require(Screenshot.render(src,canvas:size,selection:crop,marks:[
            .box(CGRect(x:45,y:10,width:130,height:30)),.text("Test",CGPoint(x:55,y:12))]))
        #expect(plain.width == 300 && marked.height == 80)
        let a = NSBitmapImageRep(cgImage:plain), b = NSBitmapImageRep(cgImage:marked)
        #expect((a.colorAt(x:12,y:40)?.usingColorSpace(.sRGB)?.blueComponent ?? 0) > 0.9)
        #expect((b.colorAt(x:12,y:40)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.8)
        let hasText = (30..<110).contains { x in
            (20..<60).contains { y in (b.colorAt(x:x,y:y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.7 }
        }
        #expect(hasText)
    }
    @Test func visionReadsFixture() async throws {
        let recognized = try await Screenshot.recognize(fixture()).filter { !$0.isWhitespace }
        #expect(recognized.contains("文字"))
        #expect(recognized.uppercased().contains("MAC2026"))
    }
    @Test func preparedRecognitionOnSmallAndTallPages() async throws {
        let prepared = await Screenshot.prepareRecognition()
        #expect(prepared)
        let text = ["截图文字识别 Mac 2026", "项目进度 更新历史记录", "新增权限控制 FAH13520", "快捷键 Option + A", "移动端 查询附近企业", "订单金额 12345.67"]
        for (w,h,n,font) in [(1000,460,6,32),(2880,1800,36,26)] {
            let ctx = try #require(CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(x:0,y:0,width:w,height:h))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
            let expected = (0..<n).map { text[$0 % text.count] }
            for (i,line) in expected.enumerated() {
                (line as NSString).draw(at:CGPoint(x:40,y:h-(i+1)*h/(n+1)),
                    withAttributes:[.font:NSFont.systemFont(ofSize:CGFloat(font)),.foregroundColor:NSColor.black])
            }
            NSGraphicsContext.restoreGraphicsState()
            let image = try #require(ctx.makeImage())
            let start = ContinuousClock.now
            let result = try await Screenshot.recognize(image)
            let lines = result.split(separator:"\n").map { String($0.filter { !$0.isWhitespace }) }
            let matches = zip(lines,expected).filter { $0.0 == $0.1.filter { !$0.isWhitespace } }.count
            print("Prepared OCR",n,start.duration(to:.now),lines.count,matches)
            #expect(lines.count == n)
            #expect(matches >= n-1)
        }
    }
}
