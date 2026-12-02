import Foundation
import CryptoKit
import ImageIO
import CoreGraphics

public extension PasteboardSnapshot {
    /// Equality of usable content, not preview text. Formatting, image bytes,
    /// file URLs and item order still distinguish records. No whitespace trimming.
    var contentIdentity: String {
        if contentKind == "file", !fileURLs.isEmpty { return forSystemPaste.fingerprint }
        // A rich selection can include a bitmap preview of the first attachment.
        // Its links, text and other attachments still belong to the selection.
        let includesDocument = items.contains { item in
            ["public.html", "public.rtf", "com.apple.flat-rtfd", "com.adobe.pdf"].contains {
                item.representations[$0] != nil
            }
        }
        if !includesDocument, contentKind == "image", let imageKey = imageContentIdentity { return imageKey }
        let normalized = Self(items: items.map { item in
            var reps = item.representations.filter { type, bytes in
                !Self.isTransportType(type) && !Self.isPromiseType(type) && !bytes.isEmpty
                    && type != "com.apple.traditional-mac-plain-text"
                    && !type.hasPrefix("com.trolltech.anymime.")
            }
            if let text = Self(items: [item]).plainText {
                reps["public.utf8-plain-text"] = Data(text.utf8)
                for type in ["public.utf16-plain-text", "public.utf16-external-plain-text", "NSStringPboardType"] { reps[type] = nil }
            }
            // Clipboard bridges can add an RTF directory containing exactly the
            // existing RTF bytes. Attachments or differing RTF remain significant.
            if let rtfd = reps["com.apple.flat-rtfd"], let rtf = Self.textOnlyRTF(in: rtfd),
               reps["public.rtf"] == nil || reps["public.rtf"] == rtf {
                reps["com.apple.flat-rtfd"] = nil
                reps["public.rtf"] = rtf
            }
            if let html = reps["public.html"], let doc = HTMLContent.document(html) {
                // Browser headers/comments describe the copy operation, not content.
                for node in (try? doc.nodes(forXPath: "//comment()|//meta")) ?? [] { node.detach() }
                func sortAttributes(_ node: XMLNode) {
                    if let element = node as? XMLElement, let attrs = element.attributes {
                        element.attributes = attrs.sorted { ($0.name ?? "") < ($1.name ?? "") }
                    }
                    for child in node.children ?? [] { sortAttributes(child) }
                }
                sortAttributes(doc)
                reps["public.html"] = Data(doc.xmlString.utf8)
                // AppKit may synthesize RTF from the same HTML when re-copying.
                // HTML is authoritative unless RTF has an independent image.
                if reps["public.rtf"].map({ String(decoding: $0, as: UTF8.self).contains("\\pict") }) != true {
                    reps["public.rtf"] = nil
                }
            }
            // UTF8/HTML/RTF/RTFD retain their actual semantics. Unknown nonempty
            // custom formats remain significant instead of being blindly dropped.
            return .init(representations: reps)
        })
        return normalized.fingerprint
    }

    private static func textOnlyRTF(in data: Data) -> Data? {
        guard data.count <= 4 * 1024 * 1024, data.starts(with: Data("rtfd".utf8)),
              let wrapper = FileWrapper(serializedRepresentation: data),
              wrapper.isDirectory, let files = wrapper.fileWrappers, files.count == 1,
              let body = files["TXT.rtf"], body.isRegularFile,
              let bytes = body.regularFileContents, bytes.starts(with: Data("{\\rtf".utf8)) else { return nil }
        return bytes
    }

    private var imageContentIdentity: String? {
        var images: [PasteboardItemSnapshot] = []
        for item in items {
            let types = ["public.png", "public.tiff", "public.jpeg", "public.heic", "org.webmproject.webp"]
            guard let bytes = types.compactMap({ item.representations[$0] }).first,
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil), CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 32 * 1024 * 1024 / 4 / height,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let pixels = context.data else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            images.append(.init(representations: ["org.clipflow.identity.rgba": Data(bytes: pixels, count: width * height * 4),
                "org.clipflow.identity.size": Data("\(width)x\(height)".utf8)]))
        }
        return images.isEmpty ? nil : Self(items: images).fingerprint
    }
}
