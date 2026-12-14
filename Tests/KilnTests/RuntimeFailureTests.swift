import XCTest
@testable import Kiln

@MainActor
final class RuntimeFailureTests: XCTestCase {
    func testRenderErrorsArriveAfterUpdateOnlyOnce() async throws {
        let session = KilnNetworkSession(approve: { _ in false })
        defer { session.cancel() }
        var calls = [String]()
        session.onRuntimeError = { calls.append($0) }
        let built = try KilnEngine.compile("""
            import SwiftUI
            struct ContentView: View {
                @State var count = 0
                var body: some View { Text("Books: \\(conut)") }
            }
            """, network: session)
        let probe = KProbe(interp: built.interp, ticks: 1)
        probe.run(built.root)
        XCTAssertTrue(built.interp.errors.first?.contains("conut") == true)
        session.reportRuntimeError("second")
        XCTAssertTrue(calls.isEmpty)
        for _ in 0..<100 where calls.isEmpty { await Task.yield() }
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls.first?.contains("conut") == true)
    }

    func testCancellationAndConcurrentRendersAreIndependent() async throws {
        let old = KilnNetworkSession(approve: { _ in false })
        old.onRuntimeError = { _ in XCTFail("A closed render reported an error") }
        old.reportRuntimeError("closed")
        old.cancel()
        old.reportRuntimeError("late")
        let fresh = KilnNetworkSession(approve: { _ in false })
        defer { fresh.cancel() }
        var text: String?
        fresh.onRuntimeError = { text = $0 }
        fresh.reportRuntimeError(String(repeating: "📍", count: 4096))
        for _ in 0..<100 where text == nil { await Task.yield() }
        XCTAssertTrue(try XCTUnwrap(text).utf8.count <= 1_024)
        XCTAssertTrue(text?.hasPrefix("📍") == true)
    }
}
