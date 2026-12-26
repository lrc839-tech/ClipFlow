// Link this fixture with CaptureView.swift and ClipFlowCore. Uses only an offscreen
// synthetic frame and in-process view events. Never accesses the system clipboard.
import AppKit
import ClipFlowCore

@main struct CaptureSmoke {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let screen = NSScreen.main!
        let canvas = CGSize(width:900,height:550)
        let ctx = CGContext(data:nil,width:1800,height:1100,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x:0,y:0,width:1800,height:1100))
        let window = NSWindow(contentRect:CGRect(origin:CGPoint(x:-20000,y:-20000),size:canvas),
            styleMask:.borderless,backing:.buffered,defer:false)
        let v = CaptureView(image:ctx.makeImage()!,screen:screen,useWindowLookup:false)
        window.contentView = v
        v.frame = CGRect(origin:.zero,size:canvas)
        var copies = [PasteboardSnapshot]()
        v.copy = { copies.append($0) }
        func event(_ type:NSEvent.EventType,_ x:CGFloat,_ y:CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with:type,location:CGPoint(x:x,y:y),modifierFlags:[],timestamp:0,
                windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
        }
        func drag(_ x:CGFloat,_ y:CGFloat,_ u:CGFloat,_ w:CGFloat) {
            v.mouseDown(with:event(.leftMouseDown,x,y))
            v.mouseDragged(with:event(.leftMouseDragged,u,w))
            v.mouseUp(with:event(.leftMouseUp,u,w))
        }
        v.hover(CGPoint(x:150,y:150))
        drag(100,120,760,480)
        v.layoutSubtreeIfNeeded()
        let bar = v.subviews.compactMap { $0 as? NSStackView }.first!
        precondition(!bar.isHidden && bar.frame.width > 240 && v.bounds.contains(bar.frame))
        let buttons = bar.arrangedSubviews.compactMap { $0 as? NSButton }
        precondition(buttons.count == 7 && copies.isEmpty)
        buttons[1].performClick(nil)
        drag(160,230,350,340)
        buttons[2].performClick(nil)
        v.mouseDown(with:event(.leftMouseDown,390,295))
        let field = v.subviews.compactMap { $0 as? NSTextField }.first!
        field.stringValue = "Demo"
        buttons[6].performClick(nil)
        precondition(copies.count == 1)
        func bitmap(_ index:Int) -> NSBitmapImageRep {
            NSBitmapImageRep(data:copies[index].items[0].representations["public.png"]!)!
        }
        let b = bitmap(0)
        precondition(b.pixelsWide == 1320 && b.pixelsHigh == 720)
        func red(_ image:NSBitmapImageRep,_ x:Int,_ y:Int) -> Bool {
            (image.colorAt(x:x,y:y)?.usingColorSpace(.sRGB)?.greenComponent ?? 1) < 0.5
        }
        precondition(red(b,122,320))
        precondition((580..<710).contains { x in (330..<390).contains { red(b,x,$0) } })
        buttons[3].performClick(nil)
        buttons[3].performClick(nil)
        buttons[6].performClick(nil)
        precondition(!red(bitmap(1),122,320))
        var cancelled = false
        v.cancel = { cancelled = true }
        buttons[5].performClick(nil)
        precondition(cancelled && copies.count == 2)
        print("PASS synthetic drag, toolbar, text, red box, 2× crop, undo, copy, cancel")
    }
}
