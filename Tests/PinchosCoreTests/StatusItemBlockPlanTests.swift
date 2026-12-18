import CoreGraphics
import XCTest
@testable import PinchosCore

final class StatusItemBlockPlanTests: XCTestCase {
    func testBlockPositionsDescendLeftToRightUnderStableNames() {
        var plan = StatusItemBlockPlan(generation: 0)
        let placements = plan.placeItems(["claude", "codex", "disk"])

        XCTAssertEqual(placements.map(\.autosaveName), [
            "pinchos.g0.item.claude", "pinchos.g0.item.codex", "pinchos.g0.item.disk",
        ])
        let positions = placements.map(\.preferredPosition)
        XCTAssertEqual(positions, positions.sorted(by: >), "larger positions sit further left")
        XCTAssertEqual(Set(positions).count, 3)
        // The whole block fits in a sliver no other app's position falls in.
        XCTAssertLessThan(positions[0] - positions[2], 1)
        XCTAssertGreaterThan(positions[2], 99_999)

        var again = StatusItemBlockPlan(generation: 0)
        XCTAssertEqual(again.placeItems(["claude", "codex", "disk"]), placements)
    }

    func testLeadingItemsLandLeftOfTheBlockAndOfEachOther() {
        var plan = StatusItemBlockPlan(generation: 0)
        let block = plan.placeItems(["a", "b"])
        let first = plan.placeLeadingItem("c")
        let second = plan.placeLeadingItem("d")

        XCTAssertGreaterThan(first.preferredPosition, block[0].preferredPosition)
        XCTAssertGreaterThan(second.preferredPosition, first.preferredPosition)
        XCTAssertLessThan(second.preferredPosition, plan.recoveryPlacement.preferredPosition)
    }

    func testLeadingItemBeforeAnyBlockIsPlaced() {
        var plan = StatusItemBlockPlan(generation: 0)
        let only = plan.placeLeadingItem("a")
        XCTAssertLessThan(only.preferredPosition, plan.recoveryPlacement.preferredPosition)
        XCTAssertEqual(only.autosaveName, "pinchos.g0.item.a")
    }

    func testPinchosOwnedItemsSitAtTheLeadingEdge() {
        var plan = StatusItemBlockPlan(generation: 0)
        let block = plan.placeItems((0..<200).map { "item\($0)" })
        XCTAssertGreaterThan(plan.recoveryPlacement.preferredPosition, block[0].preferredPosition)
        XCTAssertGreaterThan(plan.collapsedTrayPlacement.preferredPosition, block[0].preferredPosition)
        XCTAssertNotEqual(plan.recoveryPlacement.autosaveName, plan.collapsedTrayPlacement.autosaveName)
    }

    func testAdvancingGenerationUsesNewNamesAndADisjointRange() {
        var plan = StatusItemBlockPlan(generation: 3)
        let old = plan.placeItems(["a", "b"])
        let oldRecovery = plan.recoveryPlacement
        plan.advanceGeneration()
        let new = plan.placeItems(["a", "b"])

        XCTAssertEqual(plan.generation, 4)
        XCTAssertTrue(Set(old.map(\.autosaveName)).isDisjoint(with: new.map(\.autosaveName)))
        XCTAssertNotEqual(oldRecovery.autosaveName, plan.recoveryPlacement.autosaveName)
        XCTAssertGreaterThan(new[1].preferredPosition, oldRecovery.preferredPosition)
    }

    func testContiguityRequiresAbuttingFramesInOrder() {
        func frame(_ x: CGFloat, _ width: CGFloat) -> CGRect {
            CGRect(x: x, y: 0, width: width, height: 24)
        }
        XCTAssertTrue(StatusItemBlockPlan.isContiguous([]))
        XCTAssertTrue(StatusItemBlockPlan.isContiguous([frame(10, 40)]))
        XCTAssertTrue(StatusItemBlockPlan.isContiguous([frame(10, 40), frame(50, 30), frame(80, 20)]))
        XCTAssertFalse(
            StatusItemBlockPlan.isContiguous([frame(10, 40), frame(90, 30)]),
            "another app's item sits in the gap"
        )
        XCTAssertFalse(
            StatusItemBlockPlan.isContiguous([frame(50, 30), frame(10, 40)]),
            "abutting but out of declaration order"
        )
    }
}
