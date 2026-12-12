import XCTest
@testable import NewIMIOS

final class LifecycleTests: XCTestCase {
    func testBackgroundAndPathChangesDriveOneConnection() {
        var state = LifecycleState()
        XCTAssertNil(state.updatePath(reachable: true))
        XCTAssertEqual(state.setForeground(true), .networkAvailable)
        XCTAssertNil(state.setForeground(true))
        XCTAssertEqual(state.updatePath(reachable: true), .networkChanged)
        XCTAssertEqual(state.setForeground(false), .networkLost)
        XCTAssertNil(state.updatePath(reachable: false))
        XCTAssertNil(state.setForeground(true))
        XCTAssertEqual(state.updatePath(reachable: true), .networkAvailable)
        XCTAssertEqual(state.updatePath(reachable: false), .networkLost)
        XCTAssertNil(state.setForeground(false))
    }
}
