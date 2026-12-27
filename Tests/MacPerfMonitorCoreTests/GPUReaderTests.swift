import XCTest

@testable import MacPerfMonitorCore

final class GPUReaderTests: XCTestCase {
    private func settle(after last: Double?, _ readings: [Double?]) -> (value: Double?, reads: Int)
    {
        var reads = 0
        let sample = GPUReader.settled(
            after: last,
            read: {
                defer { reads += 1 }
                return readings[min(reads, readings.count - 1)].map {
                    GPUSample(utilization: $0)
                }
            }, pause: {})
        return (sample?.utilization, reads)
    }

    func testASuddenZeroIsAskedAgain() {
        XCTAssertEqual(settle(after: 28, [0, 27]).value, 27)
        XCTAssertEqual(settle(after: 28, [0, 0, 31]).value, 31)
        XCTAssertEqual(settle(after: nil, [0, 27]).value, 27)
    }

    func testARealIdleGPUIsBelievedAndCostsNothingAfterwards() {
        let first = settle(after: 28, [0])
        XCTAssertEqual(first.value, 0)
        XCTAssertEqual(first.reads, 3)
        XCTAssertEqual(settle(after: 0, [0]).reads, 1)
    }

    func testAnOrdinaryOrMissingReadingIsTakenAsItIs() {
        XCTAssertEqual(settle(after: 28, [12]).reads, 1)
        let missing = settle(after: 28, [nil])
        XCTAssertNil(missing.value)
        XCTAssertEqual(missing.reads, 1)
    }
}
