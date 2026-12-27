// SPDX-License-Identifier: MIT
import XCTest

@testable import MacPerfMonitor

final class EnergyFlowLayoutTests: XCTestCase {
    func testNarrowCanvasKeepsTheMinimumNameWidth() {
        XCTAssertEqual(EnergyFlowView.processNodeWidth(canvasWidth: 0), 132)
        XCTAssertEqual(EnergyFlowView.processNodeWidth(canvasWidth: 600), 132)
    }

    func testNamesWidenWithTheCanvasUpToALimit() {
        let medium = EnergyFlowView.processNodeWidth(canvasWidth: 800)
        XCTAssertGreaterThan(medium, 132)
        XCTAssertGreaterThan(EnergyFlowView.processNodeWidth(canvasWidth: 900), medium)
        XCTAssertEqual(EnergyFlowView.processNodeWidth(canvasWidth: 3000), 280)
    }
}
