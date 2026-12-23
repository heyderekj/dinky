import DinkyCoreShared
import XCTest

final class FinderSizeTests: XCTestCase {
    func testCountsLikeFinder() {
        XCTAssertEqual(FinderSize.megabytes(3_890_000), 3.89, accuracy: 0.0001)
    }

    /// A file at its limit must not read as over it in the results list.
    func testLimitsMatchWhatTheListShows() {
        XCTAssertEqual(FinderSize.limitBytes(savedKB: 10 * 1024), 10_000_000)
        XCTAssertEqual(FinderSize.limitBytes(savedKB: 512), 500_000)
        for saved in [1, 2, 512, 1024, 2048, 5 * 1024, 10 * 1024] {
            let kb = FinderSize.limitKB(savedKB: saved)
            XCTAssertGreaterThanOrEqual(kb, 1)
            if saved > 1 { XCTAssertLessThanOrEqual(Int64(kb) * 1024, FinderSize.limitBytes(savedKB: saved)) }
        }
    }
}
