import Testing
import Foundation
@testable import ClipFlowCore

struct FloatingPanelLayoutTests {
    @Test func dockMagnificationKeepsTwelveRowsWithinUnchangedPanel() {
        for focus in [nil,0,5,11] as [Int?] {
            let sizes = FloatingPanelLayout.rowHeights(available:240,hovered:focus)
            #expect(sizes.count == 12)
            #expect(abs(sizes.reduce(0,+)-240) < 0.001)
            #expect(sizes.allSatisfy { $0 > 0 })
            if let focus {
                #expect(sizes[focus] > 28 && sizes[focus] < 34)
                #expect(sizes[(focus+6)%12] < 20)
                #expect(sizes[focus == 11 ? 10 : focus+1] > sizes[(focus+6)%12])
            } else { #expect(sizes.allSatisfy { abs($0-20) < 0.001 }) }
        }
    }
    @Test func hoverMovesRowBoundariesByLessThanOneRow() {
        for focus in 0..<12 {
            var boundary: CGFloat = 0
            let heights = FloatingPanelLayout.rowHeights(available: 240, hovered: focus)
            for (index, height) in heights.enumerated() {
                boundary += height
                #expect(abs(boundary - CGFloat(index + 1) * 20) < 13)
            }
        }
    }
    @Test func invalidHoverAndZeroSpaceRemainStable() {
        #expect(FloatingPanelLayout.rowHeights(available:0,hovered:4).allSatisfy { $0 == 0 })
        #expect(FloatingPanelLayout.rowHeights(available:240,hovered:20) == FloatingPanelLayout.rowHeights(available:240,hovered:nil))
    }
}

struct HistoryRevealTests {
    @Test func revealFindsCorrectPageAfterReorderingAndDeletion() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let store=try HistoryStore(directory:directory)
        var ids:[UUID]=[]
        for n in 0..<117 { ids.append(try await store.record(snapshot:.text("reveal-fixture-\(n)")).id) }
        #expect(try await store.pageOffset(containing:ids[116]) == 0)
        #expect(try await store.pageOffset(containing:ids[40]) == 50)
        #expect(try await store.pageOffset(containing:ids[0]) == 100)
        let page=try #require(try await store.pageOffset(containing:ids[0]))
        #expect(try await store.load(limit:50,offset:page).contains { $0.id == ids[0] })
        try await store.moveToFront(id:ids[0])
        #expect(try await store.pageOffset(containing:ids[0]) == 0)
        try await store.delete(id:ids[0])
        #expect(try await store.pageOffset(containing:ids[0]) == nil)
    }
}
