import CoreGraphics
import Foundation

/// Where one native status item sits in the menu bar: the name macOS files
/// its position under, and the position Pinchos asks for before creating it.
public struct StatusItemPlacement: Equatable, Sendable {
    public let autosaveName: String
    public let preferredPosition: Double

    public init(autosaveName: String, preferredPosition: Double) {
        self.autosaveName = autosaveName
        self.preferredPosition = preferredPosition
    }
}

/// Assigns every Pinchos status item a placement so the items form one
/// contiguous block, in declaration order, at the leading (left) end of the
/// menu bar's status area.
///
/// macOS orders status items by preferred position, larger values further
/// left, and takes an item's position from the app only while it has no
/// position of its own saved under that autosave name. The plan therefore
/// hands out tightly spaced positions far above any other app's, under names
/// scoped to a generation. Once macOS has saved a position for a name (a
/// Command-drag does that), the name can no longer be placed, so regathering
/// the block means advancing to a new generation with unused names and a
/// position range clear of the previous one.
public struct StatusItemBlockPlan: Equatable, Sendable {
    public private(set) var generation: Int
    private var nextLeadingPosition: Double

    private static let basePosition: Double = 100_000
    private static let generationSpan: Double = 1_000
    private static let itemStep: Double = 0.01
    /// Offset of the Pinchos-owned items (recovery, collapsed tray) that sit
    /// at the block's leading edge, left of every configured item.
    private static let leadingEdgeOffset: Double = 500

    public init(generation: Int) {
        self.generation = generation
        self.nextLeadingPosition = Self.anchor(for: generation) + Self.itemStep
    }

    public mutating func advanceGeneration() {
        self = StatusItemBlockPlan(generation: generation + 1)
    }

    /// Places a whole block. `ids` and the result are both in left-to-right
    /// display order.
    public mutating func placeItems(_ ids: [String]) -> [StatusItemPlacement] {
        let anchor = Self.anchor(for: generation)
        nextLeadingPosition = anchor + Double(ids.count + 1) * Self.itemStep
        return ids.enumerated().map { index, id in
            StatusItemPlacement(
                autosaveName: autosaveName(forItem: id),
                preferredPosition: anchor + Double(ids.count - index) * Self.itemStep
            )
        }
    }

    /// Places one more item immediately left of every item placed so far.
    public mutating func placeLeadingItem(_ id: String) -> StatusItemPlacement {
        let placement = StatusItemPlacement(
            autosaveName: autosaveName(forItem: id),
            preferredPosition: nextLeadingPosition
        )
        nextLeadingPosition += Self.itemStep
        return placement
    }

    public var recoveryPlacement: StatusItemPlacement {
        StatusItemPlacement(
            autosaveName: "pinchos.g\(generation).recovery",
            preferredPosition: Self.anchor(for: generation) + Self.leadingEdgeOffset
        )
    }

    public var collapsedTrayPlacement: StatusItemPlacement {
        StatusItemPlacement(
            autosaveName: "pinchos.g\(generation).tray",
            preferredPosition: Self.anchor(for: generation) + Self.leadingEdgeOffset
        )
    }

    /// Whether `frames`, given in left-to-right display order, abut with
    /// nothing between them. Fewer than two frames are trivially contiguous.
    public static func isContiguous(_ frames: [CGRect], tolerance: CGFloat = 2) -> Bool {
        zip(frames, frames.dropFirst()).allSatisfy { left, right in
            abs(right.minX - left.maxX) <= tolerance
        }
    }

    private func autosaveName(forItem id: String) -> String {
        "pinchos.g\(generation).item.\(id)"
    }

    private static func anchor(for generation: Int) -> Double {
        basePosition + Double(generation) * generationSpan
    }
}
