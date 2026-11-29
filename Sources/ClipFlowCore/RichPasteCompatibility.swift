import AppKit

/// Raster fallback for receivers which reject HTML data-URI images and RTFD.
/// The original, editable history remains untouched.
@MainActor public enum RichPasteCompatibility {
    public static func imageSnapshot(_ snapshot: PasteboardSnapshot) throws -> PasteboardSnapshot {
        guard let data = snapshot.items.first?.representations[NSPasteboard.PasteboardType.rtfd.rawValue] else { throw ImageCompletionError.invalidHTML }
        let text = try NSMutableAttributedString(data: data, options: [.documentType:NSAttributedString.DocumentType.rtfd], documentAttributes:nil)
        guard text.length <= 100_000 else { throw ImageCompletionError.tooLarge }
        let width: CGFloat = 900, padding: CGFloat = 20
        text.enumerateAttribute(.attachment, in: NSRange(location:0,length:text.length)) { value,_,_ in
            guard let attachment = value as? NSTextAttachment,
                  let bytes = attachment.fileWrapper?.regularFileContents, let image = NSImage(data:bytes), image.size.width > 0 else { return }
            let scale = min(1,(width-padding*2)/image.size.width)
            image.size = NSSize(width:image.size.width*scale,height:image.size.height*scale)
            attachment.attachmentCell = NSTextAttachmentCell(imageCell:image)
            attachment.bounds = NSRect(origin:.zero,size:image.size)
        }
        let storage = NSTextStorage(attributedString:text), layout = NSLayoutManager()
        let container = NSTextContainer(size:NSSize(width:width-padding*2,height:CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding=0; storage.addLayoutManager(layout); layout.addTextContainer(container)
        layout.ensureLayout(for:container)
        let height = ceil(layout.usedRect(for:container).height)+padding*2
        guard height > 0, height <= 18000 else { throw ImageCompletionError.tooLarge }
        let image = NSImage(size:NSSize(width:width,height:height),flipped:true) { rect in
            NSColor.white.setFill(); rect.fill()
            let range=layout.glyphRange(for:container)
            layout.drawBackground(forGlyphRange:range,at:NSPoint(x:padding,y:padding))
            layout.drawGlyphs(forGlyphRange:range,at:NSPoint(x:padding,y:padding)); return true
        }
        guard let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(width),pixelsHigh:Int(height),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
              let context=NSGraphicsContext(bitmapImageRep:bitmap) else { throw ImageCompletionError.invalidImage }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current=context
        withExtendedLifetime(storage) { image.draw(in:NSRect(x:0,y:0,width:width,height:height)) }; NSGraphicsContext.restoreGraphicsState()
        guard let png=bitmap.representation(using:.png,properties:[:]), png.count <= 64*1024*1024 else { throw ImageCompletionError.tooLarge }
        return .init(items:[.init(representations:[NSPasteboard.PasteboardType.png.rawValue:png])])
    }
}
