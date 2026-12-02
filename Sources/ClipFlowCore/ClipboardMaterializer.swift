import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A snapshot already in memory for a known ownership revision. Rollback never
/// asks an unrelated, sensitive or delayed provider to produce a fresh backup.
public struct ClipboardBackup {
    public let revision: Int
    public let snapshot: PasteboardSnapshot
    public init(revision: Int, snapshot: PasteboardSnapshot) {
        self.revision = revision
        self.snapshot = snapshot
    }
}

/// Stored history is lossless. Outgoing clipboard data is portable and ordered.
@MainActor public enum ClipboardMaterializer {
    public static func prepare(_ original: PasteboardSnapshot) throws -> PasteboardSnapshot {
        guard !original.items.isEmpty else { throw TextPasteError.unsupported }
        let source = try original.materializingImageFiles().forSystemPaste
        try source.validateFileReferences()
        return .init(items: try source.items.map { item in
            let single = PasteboardSnapshot(items: [item])
            let kind = single.contentKind
            var reps = item.representations.filter { type, bytes in
                !PasteboardSnapshot.isTransportType(type) && !PasteboardSnapshot.isPromiseType(type)
                    && !PasteboardSnapshot.isSecretType(type) && !bytes.isEmpty
                    && type != "com.apple.traditional-mac-plain-text"
                    && !type.hasPrefix("com.trolltech.anymime.")
            }
            if kind == "image" {
                addStandardImages(to: &reps)
            }
            if kind != "file", kind != "image" || single.hasDocumentBesideImage {
                if let bytes = reps["public.utf8-plain-text"], String(data: bytes, encoding: .utf8) == nil {
                    reps["public.utf8-plain-text"] = nil
                }
                let text = portableText(reps)
                if let text, !text.isEmpty {
                    reps["public.utf8-plain-text"] = Data(text.utf8)
                    if kind == "text" {
                        let url = reps["public.url"]
                        reps = ["public.utf8-plain-text": Data(text.utf8)]
                        reps["public.url"] = url
                    }
                } else if kind == "text" { throw TextPasteError.unsupported }
            }
            guard !reps.isEmpty else { throw TextPasteError.unsupported }
            return .init(representations: reps)
        })
    }

    private static func portableText(_ reps: [String: Data]) -> String? {
        if let text = PasteboardSnapshot(items: [.init(representations: reps)]).plainText, !text.isEmpty { return text }
        // No remote HTML or image fetching in the synchronous paste path.
        for (type, documentType) in [("com.apple.flat-rtfd", NSAttributedString.DocumentType.rtfd), ("public.rtf", .rtf)] {
            if let data = reps[type],
               let text = try? NSAttributedString(data: data, options: [.documentType: documentType], documentAttributes: nil).string,
               !text.isEmpty { return text }
        }
        if let html = reps["public.html"], let text = HTMLContent.plainText(html), !text.isEmpty { return text }
        if let url = reps["public.url"] { return String(data: url, encoding: .utf8) }
        return nil
    }

    private static func addStandardImages(to reps: inout [String: Data]) {
        let standard = [UTType.png.identifier, UTType.tiff.identifier]
        // Accept any actual ImageIO-readable image (including GIF and AVIF).
        // Keep its original representation for clients that support animation.
        let types = reps.keys.sorted { PasteboardSnapshot.outputTypeOrder($0) < PasteboardSnapshot.outputTypeOrder($1) }
        var source: CGImageSource?
        for type in types {
            guard let bytes = reps[type], let candidate = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetCount(candidate) > 0 else {
                if standard.contains(type) { reps[type] = nil }
                continue
            }
            if source == nil { source = candidate }
        }
        guard !standard.allSatisfy({ reps[$0] != nil }), let source,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 256 * 1024 * 1024 / 4 / height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return }
        for type in standard where reps[type] == nil {
            let data = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, nil)
                if CGImageDestinationFinalize(dest), data.length <= 64 * 1024 * 1024 { reps[type] = data as Data }
            }
        }
    }

    /// Validate the selection before claiming the board. After a claim only the
    /// claimed revision may be retried or rolled back, never a newer user copy.
    @discardableResult public static func write(_ snapshot: PasteboardSnapshot, to board: NSPasteboard,
                                               previous: ClipboardBackup? = nil,
                                               onChange: @escaping (Int) -> Void) throws -> Int {
        try publish(snapshot, to: board, previous: previous, onChange: onChange) { value, claim in
            try value.write(to: board, onClaim: claim)
        }
    }

    /// The writer argument permits deterministic tests of a failure after AppKit
    /// takes ownership. Real writes and restores always use NSPasteboard itself.
    static func publish(_ snapshot: PasteboardSnapshot, to board: NSPasteboard, previous: ClipboardBackup?,
                        onChange: @escaping (Int) -> Void,
                        writer: (PasteboardSnapshot, @escaping (Int) -> Void) throws -> Int) throws -> Int {
        guard !snapshot.items.isEmpty, snapshot.items.allSatisfy({ $0.representations.values.contains(where: { !$0.isEmpty }) }) else {
            throw TextPasteError.unsupported
        }
        let before = board.changeCount
        let backup = previous?.revision == before ? previous?.snapshot : nil
        if let backup, matchesSelection(snapshot, current: backup),
           let items = board.pasteboardItems, items.count == snapshot.items.count {
            // Some providers append types/data without changing ownership. Check
            // both shape and bytes against known types; never invoke unknown or
            // unavailable providers just to avoid a write.
            let matches = zip(snapshot.items, items).allSatisfy { expected, actual in
                let types = Set(actual.types.map(\.rawValue))
                let extra = types.subtracting(expected.representations.keys)
                guard Set(expected.representations.keys).isSubset(of: types),
                      extra.allSatisfy({ Self.utf16Types.contains($0) }) else { return false }
                return extra.allSatisfy { type in
                    guard let data = actual.data(forType: .init(type)) else { return false }
                    return Self.equivalentUTF16(type: type, data: data, expected: expected)
                }
            }
            if matches {
                // Same owner, same advertised shape, different bytes: the provider
                // amended the copy after capture. Leave that newer value intact.
                do { try verify(snapshot, on: board, revision: before); return before }
                catch { throw TextPasteError.clipboardChanged }
            }
        }
        guard board.changeCount == before else { throw TextPasteError.clipboardChanged }
        var owned: Int?
        let claim: (Int) -> Void = { count in owned = count; onChange(count) }
        func publishSelection() throws -> Int {
            let count = try writer(snapshot, claim)
            try verify(snapshot, on: board, revision: count)
            return count
        }
        do { return try publishSelection() }
        catch {
            guard let firstClaim = owned else { throw error }
            guard board.changeCount == firstClaim else { throw TextPasteError.clipboardChanged }
            // Retry a transient server/verification failure with the selected
            // data before considering recovery of any older selection.
            do { return try publishSelection() }
            catch {
                guard board.changeCount == owned else { throw TextPasteError.clipboardChanged }
                if let backup {
                    do { _ = try backup.write(to: board, onClaim: claim) }
                    catch { throw PasteboardLeaseError.writeAndRestoreFailed }
                }
                throw error
            }
        }
    }

    private static let utf16Types = ["public.utf16-external-plain-text", "public.utf16-plain-text"]

    private static func equivalentUTF16(type: String, data: Data, expected: PasteboardItemSnapshot) -> Bool {
        guard let reference = expected.representations["public.utf8-plain-text"],
              let text = String(data: reference, encoding: .utf8) else { return false }
        let encoding: String.Encoding = type == "public.utf16-external-plain-text" ? .utf16 : .utf16LittleEndian
        return String(data: data, encoding: encoding) == text
    }

    private static func matchesSelection(_ expected: PasteboardSnapshot, current: PasteboardSnapshot) -> Bool {
        guard expected.items.count == current.items.count else { return false }
        return zip(expected.items, current.items).allSatisfy { desired, actual in
            guard desired.representations.allSatisfy({ actual.representations[$0.key] == $0.value }) else { return false }
            return actual.representations.allSatisfy { type, data in
                desired.representations[type] != nil || (utf16Types.contains(type) && equivalentUTF16(type: type, data: data, expected: desired))
            }
        }
    }

    public static func verify(_ snapshot: PasteboardSnapshot, on board: NSPasteboard, revision: Int) throws {
        guard board.changeCount == revision else { throw TextPasteError.clipboardChanged }
        guard let items = board.pasteboardItems, items.count == snapshot.items.count else { throw PasteboardSnapshotError.couldNotWrite }
        for (expected, actual) in zip(snapshot.items, items) {
            for (type, data) in expected.representations {
                guard actual.data(forType: .init(type)) == data else { throw PasteboardSnapshotError.couldNotWrite }
            }
        }
        guard board.changeCount == revision else { throw TextPasteError.clipboardChanged }
    }
}

enum HTMLContent {
    static func document(_ data: Data) -> XMLDocument? {
        guard data.count <= 4 * 1024 * 1024, let text = String(data: data, encoding: .utf8), !text.localizedCaseInsensitiveContains("<!ENTITY") else { return nil }
        return try? XMLDocument(xmlString: "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">" + text, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
    }
    static func plainText(_ data: Data) -> String? {
        guard let doc = document(data) else { return nil }
        for node in (try? doc.nodes(forXPath: "//script|//style|//head")) ?? [] { node.detach() }
        for node in (try? doc.nodes(forXPath: "//br|//p|//div|//li|//tr|//h1|//h2|//h3|//pre")) ?? [] {
            if node.name == "br" { node.stringValue = "\n" }
            else { (node as? XMLElement)?.addChild(XMLNode.text(withStringValue: "\n") as! XMLNode) }
        }
        return ((try? doc.nodes(forXPath: "//body"))?.first ?? doc.rootElement())?.stringValue
    }
}
