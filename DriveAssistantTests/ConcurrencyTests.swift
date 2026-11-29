import XCTest
@testable import DriveAssistant

final class ConcurrencyTests: XCTestCase {
    func testDiagnosticsLogStoreConcurrentWritesAndClear() async {
        let store = DiagnosticsLogStore()
        let expectation = expectation(description: "Concurrent tasks")
        expectation.expectedFulfillmentCount = 2

        Task.detached {
            for i in 0..<100 {
                await store.record(type: "test_\(i)")
            }
            expectation.fulfill()
        }

        Task.detached {
            await store.clear()
            expectation.fulfill()
        }

        await fulfillment(of: [expectation], timeout: 5.0)
    }
}
