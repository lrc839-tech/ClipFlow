import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A selected local picture or a newly captured WeChat screenshot may disappear
/// when another clipboard client starts an empty generation. Observation never writes.
/// Only the paste key's caller may ask for the picture and republish it.
@MainActor public final class RepeatImageSelection {
    private struct Selection {
        let id = UUID()
        let snapshot: PasteboardSnapshot
        let expires: TimeInterval
        var publishedTypes: Set<String>
        var revision: Int
        var publishedAt: TimeInterval
        var emptySince: TimeInterval?
        var requested = false
        var pixelsVerified = false
    }

    private static let clearWindow: TimeInterval = 3
    // Providers sometimes declare an empty board and fill it without advancing
    // changeCount. Wait beyond ClipboardMonitor's last 600ms retry.
    private static let settleTime: TimeInterval = 0.65
    private static let lifetime: TimeInterval = 60
    private static let byteLimit = 16 * 1024 * 1024
    private nonisolated static let pixelLimit = 32 * 1024 * 1024
    private static let bitmapTypes: Set<String> = [UTType.png.identifier, UTType.tiff.identifier]
    private static let boardTypes = bitmapTypes.union(["Apple PNG pasteboard type", "NeXT TIFF v4.0 pasteboard type"])
    public static let weChatScreenshotType = "com.trolltech.anymime.WeChatScreenshotFormat"
    private static let weChatItemTypes = bitmapTypes.union([weChatScreenshotType, "com.trolltech.anymime.application--x-capturer-status"])
    private let clock: () -> TimeInterval
    private var selection: Selection?
    private var validation: Task<Void, Never>?

    public init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    public var isArmed: Bool { liveSelection(at: clock()) != nil }
    public var expiresAt: TimeInterval? { liveSelection(at: clock())?.expires }
    public func reset() {
        validation?.cancel()
        validation = nil
        selection = nil
    }

    /// Call only after the user's own selection was successfully verified.
    /// Selecting other content always invalidates the earlier picture.
    public func arm(_ verified: ClipboardBackup) {
        guard let selected = begin(verified) else { return }
        finishValidation(Self.hasDecodablePixels(selected.snapshot), id: selected.id)
    }

    /// The app uses this entry point on the critical path between publication
    /// and sending the first paste. ImageIO work stays off the keyboard thread.
    public func armAsynchronously(_ verified: ClipboardBackup) {
        guard let selected = begin(verified) else { return }
        validateAsynchronously(selected)
    }

    /// Only complete external captures come from the monitor. Require the original
    /// generation and its full observed type set, including board-only declarations.
    /// The frontmost app is not evidence of the source when a screenshot overlay closes.
    @discardableResult public func armWeChatScreenshot(_ captured: ClipboardBackup, advertisedTypes: [String],
                                                      on board: NSPasteboard) -> Bool {
        reset()
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return false }
        guard captured.snapshot.items.count == 1 else { return false }
        let reps = captured.snapshot.items[0].representations
        let originalTypes = Set(reps.keys)
        guard originalTypes.contains(Self.weChatScreenshotType), originalTypes.isSubset(of: Self.weChatItemTypes),
              !originalTypes.isDisjoint(with: Self.bitmapTypes), board.changeCount == captured.revision,
              let types = board.types, let items = board.pasteboardItems, items.count == 1,
              Set(items[0].types.map(\.rawValue)) == originalTypes else { return false }
        let declarations = originalTypes.union(types.map(\.rawValue))
        guard declarations == Set(advertisedTypes), declarations.isSubset(of: Self.boardTypes.union(originalTypes)),
              board.changeCount == captured.revision else { return false }
        // Qt's marker identifies the input. A destination should receive only pixels.
        let pixels = PasteboardSnapshot(items: [.init(representations: reps.filter { Self.bitmapTypes.contains($0.key) })])
        guard let selected = begin(.init(revision: captured.revision, snapshot: pixels), publishedTypes: originalTypes)
        else { return false }
        validateAsynchronously(selected)
        return true
    }

    private func validateAsynchronously(_ selected: Selection) {
        validation = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let valid = Self.hasDecodablePixels(selected.snapshot)
            guard !Task.isCancelled else { return }
            await self?.finishValidation(valid, id: selected.id)
        }
    }

    private func begin(_ verified: ClipboardBackup, publishedTypes: Set<String>? = nil) -> Selection? {
        reset()
        guard let retained = Self.recoverySnapshot(verified.snapshot) else { return nil }
        let now = clock()
        selection = Selection(snapshot: retained, expires: now + Self.lifetime,
                              publishedTypes: publishedTypes ?? Set(verified.snapshot.items[0].representations.keys),
                              revision: verified.revision, publishedAt: now)
        return selection
    }

    private func finishValidation(_ valid: Bool, id: UUID) {
        guard liveSelection(at: clock())?.id == id else { return }
        validation = nil
        if valid { selection?.pixelsVerified = true }
        else { reset() }
    }

    /// Read only the shape, never provider bytes. nil denotes unknown/unreadable
    /// and is distinct from a positively observed empty array.
    @discardableResult public func observe(_ board: NSPasteboard) -> Bool {
        guard let live = liveSelection(at: clock()) else { return false }
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { reset(); return false }
        let revision = board.changeCount
        guard let types = board.types, let items = board.pasteboardItems else { reset(); return false }
        let empty = types.isEmpty && items.isEmpty
        if revision == live.revision {
            guard items.count == 1, types.allSatisfy({ Self.boardTypes.contains($0.rawValue) || live.publishedTypes.contains($0.rawValue) }),
                  Set(items[0].types.map(\.rawValue)) == live.publishedTypes
            else { reset(); return false }
        }
        guard board.changeCount == revision else { reset(); return false }
        return observe(revision: revision, isEmpty: empty)
    }

    /// A new or incompletely known owner always wins. A missed generation is
    /// equally disqualifying, even if the newest observation is also empty.
    @discardableResult public func observe(revision: Int, isEmpty: Bool) -> Bool {
        let now = clock()
        guard var live = liveSelection(at: now) else { return false }
        if revision == live.revision && !isEmpty && live.emptySince == nil { return false }
        let (next, overflow) = live.revision.addingReportingOverflow(1)
        guard !overflow, revision == next, isEmpty else { reset(); return false }
        if let since = live.emptySince { return live.pixelsVerified && now - since >= Self.settleTime }
        live.emptySince = now
        selection = live
        return false
    }

    /// Recheck at key-down as well as when deciding whether the key is eligible.
    /// The caller also checks the revision immediately before publishing.
    public func candidate(on board: NSPasteboard) -> PasteboardSnapshot? {
        guard observe(board) else { return nil }
        selection?.requested = true
        return selection?.snapshot
    }

    public func candidate(revision: Int, isEmpty: Bool) -> PasteboardSnapshot? {
        guard observe(revision: revision, isEmpty: isEmpty) else { return nil }
        selection?.requested = true
        return selection?.snapshot
    }

    /// A successful user-triggered recovery starts a new clear window but
    /// never extends the deadline of the original selection or screenshot.
    public func didRestore(revision: Int) {
        let now = clock()
        guard var live = liveSelection(at: now), live.requested else { reset(); return }
        let (expected, overflow) = live.revision.addingReportingOverflow(2)
        guard !overflow, revision == expected else { reset(); return }
        live.revision = revision
        live.publishedTypes = Set(live.snapshot.items[0].representations.keys)
        live.publishedAt = now
        live.emptySince = nil
        live.requested = false
        selection = live
    }

    private func liveSelection(at now: TimeInterval) -> Selection? {
        guard let live = selection, now >= live.publishedAt, now < live.expires,
              live.emptySince != nil || now - live.publishedAt <= Self.clearWindow
        else { reset(); return nil }
        return live
    }

    /// Prefer the complete pair. A valid uncompressed TIFF may dwarf its PNG
    /// even for an ordinary screenshot. Drop that redundant representation
    /// before storing the selection or scheduling any asynchronous work.
    private static func recoverySnapshot(_ snapshot: PasteboardSnapshot) -> PasteboardSnapshot? {
        guard snapshot.items.count == 1 else { return nil }
        let reps = snapshot.items[0].representations
        guard !reps.isEmpty, Set(reps.keys).isSubset(of: bitmapTypes),
              reps.values.allSatisfy({ !$0.isEmpty }) else { return nil }
        if let png = reps[UTType.png.identifier], let tiff = reps[UTType.tiff.identifier] {
            guard png.count <= byteLimit else { return nil }
            if tiff.count > byteLimit - png.count {
                // Discard its bytes, but still reject a mislabeled or multipage
                // TIFF. Reading ImageIO metadata does not request its pixels.
                guard imageSource(tiff, type: UTType.tiff.identifier) != nil else { return nil }
                return .init(items: [.init(representations: [UTType.png.identifier: png])])
            }
        } else {
            guard let only = reps.values.first, only.count <= byteLimit else { return nil }
        }
        return snapshot
    }

    private nonisolated static func imageSource(_ bytes: Data, type: String) -> CGImageSource? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == type, CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0,
              width <= pixelLimit / height else { return nil }
        return source
    }

    private nonisolated static func hasDecodablePixels(_ snapshot: PasteboardSnapshot) -> Bool {
        let thumbnailOptions = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                kCGImageSourceShouldCacheImmediately: true,
                                kCGImageSourceThumbnailMaxPixelSize: 1] as CFDictionary
        return snapshot.items[0].representations.allSatisfy { type, bytes in
            guard !Task.isCancelled, let source = imageSource(bytes, type: type),
                  CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) != nil
            else { return false }
            return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        }
    }
}
