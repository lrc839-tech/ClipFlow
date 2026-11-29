import Foundation

/// Keeps all twelve physical slots inside the same panel while magnifying a row.
public enum FloatingPanelLayout {
    public static func rowHeights(available: CGFloat, hovered: Int?) -> [CGFloat] {
        let focus = hovered.flatMap { (0..<12).contains($0) ? $0 : nil }
        let weights: [CGFloat] = (0..<12).map { index in
            guard let focus else { return 1 }
            switch abs(index - focus) {
            case 0: return 4.8
            case 1: return 1.45
            default: return 0.85
            }
        }
        let total = weights.reduce(0,+)
        return weights.map { max(0,available) * $0 / total }
    }
}
