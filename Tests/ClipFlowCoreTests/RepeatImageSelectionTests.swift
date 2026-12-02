import AppKit
import ImageIO
import Testing
@testable import ClipFlowCore

@Suite(.serialized) @MainActor
struct RepeatImageSelectionTests {
    private func image() throws -> PasteboardSnapshot {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 8, bitsPerPixel: 32))
        bitmap.setColor(.systemRed, atX: 0, y: 0)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let tiff = try #require(bitmap.tiffRepresentation)
        return .init(items: [.init(representations: ["public.png": png, "public.tiff": tiff])])
    }

    private static let weChat = "com.trolltech.anymime.WeChatScreenshotFormat"
    private static let captureStatus = "com.trolltech.anymime.application--x-capturer-status"

    @Test func firstPasteAfterAutomaticWeChatScreenshotUsesOriginalPixelsAndStripsQtMarkers() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pixels = try image()
        var screenshot = pixels
        screenshot.items[0].representations[Self.weChat] = Data([1])
        screenshot.items[0].representations[Self.captureStatus] = Data([1])
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let source = try screenshot.write(to: board)
        let raw = try PasteboardSnapshot.captureAvailable(from: board)
        #expect(state.armWeChatScreenshot(.init(revision: source, snapshot: raw.snapshot),
                                          advertisedTypes: raw.advertisedTypes, on: board))
        #expect(!state.observe(board) && state.isArmed)
        #expect(state.candidate(on: board) == nil && board.changeCount == source)
        now = 1.45
        let empty = board.clearContents()
        #expect(!state.observe(board))
        now = 3
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !state.observe(board) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        let saved = try #require(state.candidate(on: board))
        #expect(saved == pixels)
        #expect(board.changeCount == empty && board.types?.isEmpty == true)
        let restored = try saved.write(to: board, onlyIfEmptyAt: empty)
        state.didRestore(revision: restored)
        #expect(!state.observe(board) && state.isArmed)
        #expect(try PasteboardSnapshot.capture(from: board) == pixels)
    }

    @Test func externalImagesRequireTheScreenshotMarkerAndTheCompleteCurrentDeclaration() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = RepeatImageSelection()
        let pixels = try image()
        var screenshot = pixels
        screenshot.items[0].representations[Self.weChat] = Data([1])
        for sample in [pixels, screenshot] {
            let revision = try sample.write(to: board)
            let raw = try PasteboardSnapshot.captureAvailable(from: board)
            let capture = ClipboardBackup(revision: revision, snapshot: raw.snapshot)
            let hasMarker = sample.items[0].representations[Self.weChat] != nil
            #expect(state.armWeChatScreenshot(capture, advertisedTypes: raw.advertisedTypes, on: board) == hasMarker)
            if hasMarker {
                #expect(!state.armWeChatScreenshot(capture, advertisedTypes: raw.advertisedTypes + ["org.nspasteboard.ConcealedType"], on: board))
                #expect(!state.armWeChatScreenshot(capture, advertisedTypes: raw.advertisedTypes.filter { $0 != Self.weChat }, on: board))
                board.clearContents()
                #expect(!state.armWeChatScreenshot(capture, advertisedTypes: raw.advertisedTypes, on: board))
            }
            #expect(!state.isArmed)
        }
        // Qt transport metadata by itself is not the WeChat screenshot marker.
        var generic = pixels
        generic.items[0].representations[Self.captureStatus] = Data([1])
        let revision = try generic.write(to: board)
        let raw = try PasteboardSnapshot.captureAvailable(from: board)
        #expect(!state.armWeChatScreenshot(.init(revision: revision, snapshot: raw.snapshot), advertisedTypes: raw.advertisedTypes, on: board))
    }

    @Test func screenshotWithOtherRepresentationsOrRemoteCopyWinsWithoutWriting() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = RepeatImageSelection()
        var screenshot = try image()
        screenshot.items[0].representations[Self.weChat] = Data([1])
        for extra in [NSPasteboard.PasteboardType.string.rawValue, "public.file-url", "org.nspasteboard.ConcealedType",
                      "com.apple.is-remote-clipboard", "private.metadata"] {
            let source = try screenshot.write(to: board)
            let raw = try PasteboardSnapshot.captureAvailable(from: board)
            let capture = ClipboardBackup(revision: source, snapshot: raw.snapshot)
            #expect(state.armWeChatScreenshot(capture, advertisedTypes: raw.advertisedTypes, on: board))
            board.addTypes([.init(extra)], owner: nil)
            #expect(board.changeCount == source)
            #expect(!state.observe(board) && !state.isArmed)
            // Filtered historical data cannot be used to arm a board that has additional declarations.
            #expect(!state.armWeChatScreenshot(capture, advertisedTypes: raw.advertisedTypes, on: board))
        }
        let source = try screenshot.write(to: board)
        let raw = try PasteboardSnapshot.captureAvailable(from: board)
        #expect(state.armWeChatScreenshot(.init(revision: source, snapshot: raw.snapshot), advertisedTypes: raw.advertisedTypes, on: board))
        board.clearContents()
        state.observe(board)
        board.setString("remote copy", forType: .string)
        #expect(state.candidate(on: board) == nil && !state.isArmed)
        #expect(board.string(forType: .string) == "remote copy")
    }

    @Test func onlyAnExplicitRepeatCanPublishAfterObservedClear() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let picture = try image()
        let written = try ClipboardMaterializer.write(picture, to: board) { _ in }
        state.arm(.init(revision: written, snapshot: picture))
        #expect(!state.observe(board))
        #expect(state.isArmed)
        #expect(state.candidate(on: board) == nil)

        now = 1.5
        let cleared = board.clearContents()
        #expect(cleared == written + 1)
        #expect(!state.observe(board))
        now = 1.9
        #expect(state.candidate(on: board) == nil)
        now = 3
        #expect(state.observe(board))
        let requested = try #require(state.candidate(on: board))
        #expect(board.changeCount == cleared && board.types?.isEmpty == true)
        let restored = try ClipboardMaterializer.write(requested, to: board) { _ in }
        state.didRestore(revision: restored)
        #expect(state.isArmed)
        #expect(try PasteboardSnapshot.capture(from: board) == picture)
        #expect(state.expiresAt == 60)
    }

    @Test func aNewCopyIncludingALateSameGenerationCopyWins() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let picture = try image()
        let written = try picture.write(to: board)
        state.arm(.init(revision: written, snapshot: picture))
        let cleared = board.clearContents()
        now = 1
        state.observe(board)
        now = 2
        #expect(state.observe(board))
        board.addTypes([.string], owner: nil)
        board.setString("new remote copy", forType: .string)
        #expect(board.changeCount == cleared)
        #expect(state.candidate(on: board) == nil)
        #expect(!state.isArmed)
        #expect(board.string(forType: .string) == "new remote copy")
    }

    @Test func sensitiveOrCustomTypesOnThePublishedGenerationCancelRecovery() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = RepeatImageSelection()
        let picture = try image()
        let written = try picture.write(to: board)
        state.arm(.init(revision: written, snapshot: picture))
        board.addTypes([.init("org.nspasteboard.ConcealedType")], owner: nil)
        #expect(board.changeCount == written)
        #expect(!state.observe(board))
        #expect(!state.isArmed)
    }

    @Test func skippedOwnershipAndNewerEmptyRevisionDiscardEarlierSelection() throws {
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let picture = try image()
        state.arm(.init(revision: 10, snapshot: picture))
        #expect(!state.observe(revision: 12, isEmpty: true))
        #expect(!state.isArmed)
        state.arm(.init(revision: 20, snapshot: picture))
        now = 1
        state.observe(revision: 21, isEmpty: true)
        now = 2
        #expect(state.observe(revision: 21, isEmpty: true))
        #expect(state.candidate(revision: 22, isEmpty: true) == nil)
        #expect(!state.isArmed)
    }

    @Test func repeatedRestoresDoNotExtendFirstDeadlineAndDistantClearsAreIgnored() throws {
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let picture = try image()
        state.arm(.init(revision: 100, snapshot: picture))
        now = 3.1
        #expect(!state.observe(revision: 101, isEmpty: true))
        #expect(!state.isArmed)

        now = 5
        state.arm(.init(revision: 200, snapshot: picture))
        now = 6
        state.observe(revision: 201, isEmpty: true)
        now = 62.5
        #expect(state.candidate(revision: 201, isEmpty: true) == picture)
        state.didRestore(revision: 202)
        #expect(state.expiresAt == 65)
        now = 63.5
        state.observe(revision: 203, isEmpty: true)
        now = 64.5
        #expect(state.candidate(revision: 203, isEmpty: true) == picture)
        now = 65
        #expect(state.candidate(revision: 203, isEmpty: true) == nil)
        #expect(!state.isArmed)
    }

    @Test func invalidSelectionsRevokePreviouslyArmedImage() throws {
        let picture = try image()
        let item = picture.items[0]
        let png = try #require(item.representations["public.png"])
        let state = RepeatImageSelection()
        for ineligible in [
            PasteboardSnapshot.text("text"),
            .init(items: []), .init(items: [item, item]),
            .init(items: [.init(representations: ["public.png": png, "public.file-url": Data("file:///image.png".utf8)])]),
            .init(items: [.init(representations: ["public.png": png, "private.metadata": Data()])]),
            .init(items: [.init(representations: ["public.png": png, "public.tiff": Data(repeating: 0, count: 16 * 1024 * 1024)])]),
            .init(items: [.init(representations: ["public.tiff": png])]),
            .init(items: [.init(representations: ["public.png": Data(png.prefix(24))])])
        ] {
            state.arm(.init(revision: 100, snapshot: picture))
            #expect(state.isArmed)
            state.arm(.init(revision: 101, snapshot: ineligible))
            #expect(!state.isArmed)
        }
    }

    @Test func resetAndUnrequestedOwnershipNeverRearm() throws {
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let picture = try image()
        state.arm(.init(revision: 5, snapshot: picture))
        now = 1
        state.observe(revision: 6, isEmpty: true)
        now = 2
        #expect(state.observe(revision: 6, isEmpty: true))
        state.didRestore(revision: 7)
        #expect(!state.isArmed)
        state.arm(.init(revision: 20, snapshot: picture))
        state.reset()
        #expect(state.candidate(revision: 21, isEmpty: true) == nil)
    }

    @Test func comparesCombinedRetainedBytesWithTheLimit() throws {
        var picture = try image()
        let png = try #require(picture.items[0].representations["public.png"])
        var tiff = try #require(picture.items[0].representations["public.tiff"])
        // Trailing TIFF padding is outside its image data and remains decodable.
        tiff.append(Data(repeating: 0, count: 16 * 1024 * 1024 - png.count - tiff.count))
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        picture.items[0].representations["public.tiff"] = tiff
        state.arm(.init(revision: 1, snapshot: picture))
        now = 1
        state.observe(revision: 2, isEmpty: true)
        now = 2
        #expect(state.candidate(revision: 2, isEmpty: true) == picture)
        tiff.append(0)
        picture.items[0].representations["public.tiff"] = tiff
        state.arm(.init(revision: 2, snapshot: picture))
        now = 3
        state.observe(revision: 3, isEmpty: true)
        now = 4
        let compact = try #require(state.candidate(revision: 3, isEmpty: true))
        #expect(compact.items[0].representations == ["public.png": png])
        // A TIFF-only selection cannot omit its sole representation.
        picture.items[0].representations = ["public.tiff": tiff + Data(repeating: 0, count: png.count)]
        state.arm(.init(revision: 4, snapshot: picture))
        #expect(!state.isArmed)
    }

    @Test func real4KImageRetainsPNGAndTracksBothPublishedShapes() throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3840, pixelsHigh: 2160,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 3840 * 4, bitsPerPixel: 32))
        let pixels = try #require(bitmap.bitmapData)
        memset(pixels, 255, bitmap.bytesPerRow * bitmap.pixelsHigh)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let tiff = try #require(bitmap.tiffRepresentation(using: .none, factor: 0))
        #expect(png.count < 2 * 1024 * 1024 && tiff.count > 30 * 1024 * 1024)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let original = PasteboardSnapshot(items: [.init(representations: ["public.png": png, "public.tiff": tiff])])
        let initial = try original.write(to: board)
        state.arm(.init(revision: initial, snapshot: original))
        #expect(!state.observe(board) && state.isArmed)
        now = 1
        board.clearContents()
        state.observe(board)
        now = 2
        let saved = try #require(state.candidate(on: board))
        #expect(saved.items[0].representations == ["public.png": png])
        let recovered = try saved.write(to: board)
        state.didRestore(revision: recovered)
        #expect(!state.observe(board) && state.isArmed)
        // Inspect the published item. Requesting TIFF at board level may ask
        // AppKit to synthesize one even when only PNG was explicitly written.
        let written = try #require(board.pasteboardItems?.first)
        #expect(written.types == [.png] && written.data(forType: .png) == png)
        now = 3
        board.clearContents()
        state.observe(board)
        now = 4
        #expect(state.candidate(on: board) == saved)
    }

    @Test func asyncValidationKeepsTheClearObservationAndRespectsCancellation() async throws {
        var now = 0.0
        let state = RepeatImageSelection(clock: { now })
        let picture = try image()
        state.armAsynchronously(.init(revision: 30, snapshot: picture))
        now = 1
        state.observe(revision: 31, isEmpty: true)
        now = 2
        // Still on the same actor turn: decoder completion has not delivered.
        #expect(state.candidate(revision: 31, isEmpty: true) == nil)
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !state.observe(revision: 31, isEmpty: true) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(state.candidate(revision: 31, isEmpty: true) == picture)
        state.armAsynchronously(.init(revision: 40, snapshot: picture))
        state.armAsynchronously(.init(revision: 41, snapshot: .text("new selection")))
        await Task.yield()
        #expect(!state.isArmed)
    }

    @Test func oversizedMultipageTIFFIsNotARedundantScreenshotFormat() throws {
        let picture = try image()
        let png = try #require(picture.items[0].representations["public.png"])
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let bytes = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(bytes, "public.tiff" as CFString, 2, nil))
        CGImageDestinationAddImageFromSource(target, source, 0, nil)
        CGImageDestinationAddImageFromSource(target, source, 0, nil)
        #expect(CGImageDestinationFinalize(target))
        bytes.length = 16 * 1024 * 1024
        let multipage = PasteboardSnapshot(items: [.init(representations: ["public.png": png, "public.tiff": bytes as Data])])
        let state = RepeatImageSelection()
        state.arm(.init(revision: 1, snapshot: multipage))
        #expect(!state.isArmed)
    }
}
