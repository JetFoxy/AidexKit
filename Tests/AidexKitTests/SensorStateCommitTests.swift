@testable import AidexKit
import XCTest

final class SensorStateCommitTests: XCTestCase {
    func testCommitInvokesTheOwnersHook() {
        let store = InMemorySensorStateStore()
        var calls = 0
        store.onCommit = { calls += 1 }

        store.commit()

        XCTAssertEqual(calls, 1)
    }

    func testCommitWithNoOwnerIsHarmless() {
        InMemorySensorStateStore().commit()
    }
}
