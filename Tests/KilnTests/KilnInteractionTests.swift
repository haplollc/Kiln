import XCTest
@testable import Kiln

@MainActor
final class KilnInteractionTests: XCTestCase {
    let source = #"""
    import SwiftUI
    struct ContentView: View {
        @AppStorage("tiles") private var n = 1
        @AppStorage("choice") private var name = ""
        @State private var draft = ""

        var body: some View {
            VStack {
                Text("Total \(n)")
                Button("Add tile") { n += 2 }
                TextField("Draft", text: $draft)
                Text("Editing \(draft)")
                Text(name)
                Button(action: { name = draft; draft = "" }) { Text("Keep") }
            }
        }
    }
    """#

    func testChangesRerenderAndReopenWithoutHostValues() async {
        let plan: [KilnInteraction.Step] = [.number(1), .press("Add tile"), .number(3),
            .type("Winter", field: 0), .expect("Winter"), .press("Keep"), .type("Dawn", field: 0),
            .expect("Dawn"), .reopen, .expect("Winter"), .number(3), .absent("Dawn")]
        let done = KilnInteraction.run(source, steps: plan)
        XCTAssertNil(done.problem)
        XCTAssertEqual(done.passed, plan.count)
        XCTAssertEqual(done.savedFields, 2)
        XCTAssertTrue(done.fullyObserved)
        let fresh = KilnInteraction.run(source, steps: [.number(1), .absent("Winter")])
        XCTAssertNil(fresh.problem)
        XCTAssertEqual(fresh.fields, 1)
        XCTAssertEqual(fresh.buttons, ["Add tile", "Keep"])
        XCTAssertEqual(fresh.savedFields, 0)
    }

    func testChecksCanDetectAValueThatIsLostAtReopen() async {
        let local = source.replacingOccurrences(of: #"@AppStorage("tiles")"#, with: "@State")
        let report = KilnInteraction.run(local, steps: [.press("Add tile"), .number(3), .reopen, .number(3)])
        XCTAssertEqual(report.problem, .mismatch)
        XCTAssertEqual(report.passed, 3)
        XCTAssertEqual(report.savedFields, 0)
    }

    func testMissingAndAmbiguousControlsFailSafely() async {
        let duplicate = source.replacingOccurrences(of: "Add tile", with: "Keep")
        XCTAssertEqual(KilnInteraction.run(duplicate, steps: [.press("Keep")]).problem, .ambiguousControl)
        XCTAssertEqual(KilnInteraction.run(source, steps: [.press("No")]).problem, .missingControl)
        XCTAssertEqual(KilnInteraction.run(source, steps: [.type("Test", field: -1)]).problem, .missingControl)
        XCTAssertEqual(KilnInteraction.run(source, steps: Array(repeating: .reopen, count: 33)).problem, .limit)
        XCTAssertEqual(KilnInteraction.run(source, steps: [.type(String(repeating: "a", count: 513), field: 0)]).problem, .limit)
    }

    func testUnknownContainersDoNotPassNegativeAssertions() async {
        let unknown = source.replacingOccurrences(of: "VStack {", with: "TabView {")
        let check = KilnInteraction.run(unknown, steps: [.absent("Winter")])
        XCTAssertEqual(check.problem, .unsupported)
        XCTAssertFalse(check.fullyObserved)
    }
}
