import AppKit

public struct ClipboardCaptureResult: Sendable {
    // Keep positions even when a provider cannot furnish any data for an item yet.
    // Compacting before merging retries can attach one item's bytes to a different item.
    let sourceItems: [PasteboardItemSnapshot?]
    public var snapshot: PasteboardSnapshot { PasteboardSnapshot(items: sourceItems.compactMap { $0 }) }
    public let advertisedTypes: [String]
    public let skipped: [String: String]
    public let needsRetry: Bool

    func retainingPriorItems(_ prior: [PasteboardItemSnapshot?], maxBytes: Int) -> [PasteboardItemSnapshot?] {
        guard prior.count == sourceItems.count else { return sourceItems }
        var merged = sourceItems
        var available = maxBytes - sourceItems.compactMap { $0 }.reduce(0) {
            $0 + $1.representations.values.reduce(0) { $0 + $1.count }
        }
        for (index, old) in prior.enumerated() {
            guard let old else { continue }
            // Prefer freshly read bytes; only restore previously readable types that
            // are missing from this item, within the original retained-data budget.
            var item = merged[index] ?? .init(representations: [:])
            for (type, bytes) in old.representations.sorted(by: { $0.key < $1.key })
                where item.representations[type] == nil && bytes.count <= available {
                item.representations[type] = bytes
                available -= bytes.count
            }
            if !item.representations.isEmpty { merged[index] = item }
        }
        return merged
    }
}

public extension PasteboardSnapshot {
    /// Best-effort ingestion only. Exact archival/restore uses the strict capture API.
    /// An unavailable auxiliary representation must not discard usable image/text data.
    static func captureAvailable(from board: NSPasteboard, maxBytes: Int = 64 * 1024 * 1024) throws -> ClipboardCaptureResult {
        guard maxBytes >= 0 else { throw PasteboardSnapshotError.invalidSizeLimit }
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { throw PasteboardSnapshotError.unreadableItems }
        let revision = board.changeCount
        let sources = board.pasteboardItems ?? []
        let boardTypes = board.types ?? []
        let itemTypes = sources.isEmpty ? (boardTypes.isEmpty ? [] : [boardTypes]) : sources.map(\.types)
        let allTypes = Set(itemTypes.flatMap { $0.map(\.rawValue) } + boardTypes.map(\.rawValue))
        // Secret markers veto the entire copy before reading any provider payload.
        if let secret = allTypes.first(where: isSecretType) { throw PasteboardSnapshotError.sensitiveType(secret) }

        // Budget the entire selection by format priority. An optional TIFF preview
        // on the first item must not consume the PNG or file URL of a later item.
        var candidates: [(index: Int, type: NSPasteboard.PasteboardType, order: String)] = []
        for (index, types) in itemTypes.enumerated() {
            for type in types {
                candidates.append((index, type, outputTypeOrder(type.rawValue)))
            }
        }
        candidates.sort { ($0.order, $0.index) < ($1.order, $1.index) }

        var skipped: [String: String] = [:]
        var retry = false
        var remaining = maxBytes
        var payloads = Array(repeating: [String: Data](), count: itemTypes.count)
        for (index, type, _) in candidates {
            let raw = type.rawValue
            if isPromiseType(raw) || isTransportType(raw) {
                skipped[raw] = "provider-or-transport"
                continue
            }
            // Board-level reads only identify a specific item for a single-item copy.
            let bytes = sources.isEmpty ? board.data(forType: type)
                : sources[index].data(forType: type) ?? (sources.count == 1 ? board.data(forType: type) : nil)
            guard let bytes else {
                skipped[raw] = "not-ready"
                retry = true
                continue
            }
            guard !isEmptyPayload(bytes, type: raw) else {
                skipped[raw] = "empty"
                retry = true
                continue
            }
            guard bytes.count <= remaining else {
                skipped[raw] = "capacity"
                continue
            }
            remaining -= bytes.count
            payloads[index][raw] = bytes
        }
        let items: [PasteboardItemSnapshot?] = payloads.map {
            $0.isEmpty ? nil : PasteboardItemSnapshot(representations: $0)
        }
        retry = retry || items.isEmpty || items.contains(nil)
        guard board.changeCount == revision else { throw PasteboardSnapshotError.changedDuringRead }
        return ClipboardCaptureResult(sourceItems: items, advertisedTypes: allTypes.sorted(), skipped: skipped, needsRetry: retry)
    }

    /// Empty promises, including an empty string or just its byte-order marker,
    /// have no payload to paste. A deliberate space or newline remains valid.
    private static func isEmptyPayload(_ data: Data, type: String) -> Bool {
        if data.isEmpty { return true }
        switch type {
        case "public.utf8-plain-text":
            return data.count == 3 && data.elementsEqual([0xEF, 0xBB, 0xBF])
        case "public.utf16-plain-text", "public.utf16-external-plain-text":
            return data.count == 2 && (data.elementsEqual([0xFE, 0xFF]) || data.elementsEqual([0xFF, 0xFE]))
        default:
            return false
        }
    }

    static func isSecretType(_ type: String) -> Bool {
        let type = type.lowercased()
        return type.contains("password") || ["org.nspasteboard.concealedtype", "com.agilebits.onepassword"].contains(type)
    }
    static func isPromiseType(_ type: String) -> Bool {
        let type = type.lowercased()
        return type.hasPrefix("com.apple.pasteboard.promised-") || ["apple files promise pasteboard type", "com.apple.pasteboard.filepromise"].contains(type)
    }
    static func isTransportType(_ type: String) -> Bool {
        let type = type.lowercased()
        return ["org.nspasteboard.transienttype", "org.nspasteboard.autogeneratedtype", "de.petermaurer.transientpasteboardtype", "com.apple.is-remote-clipboard", "com.bytedance.doubaoime.cross-device-clipboard.remote"].contains(type)
            || type.hasPrefix("org.chromium.internal.") || type == "org.chromium.web-custom-data" || type == "org.chromium.source-url"
    }
    static func outputTypeOrder(_ type: String) -> String {
        let order = ["public.file-url", "com.apple.flat-rtfd", "public.rtf", "public.html", "public.png", "public.jpeg", "org.webmproject.webp", "com.adobe.pdf", "public.utf8-plain-text", "public.utf16-external-plain-text", "public.tiff"]
        return String(format: "%02d", order.firstIndex(of: type) ?? 99) + type
    }
}
