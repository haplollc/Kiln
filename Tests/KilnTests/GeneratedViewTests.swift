import XCTest
@testable import Kiln

/// Ordinary mistakes in model-generated Swift must end in a diagnostic
/// that can be edited. A bad draft must not terminate the host app.
@MainActor
final class GeneratedViewTests: XCTestCase {
    func testStageNameIsNotOneCharacter() async throws {
        let modelReply = #"""
            import SwiftUI
            struct ContentView: View {
                @AppStorage("stage") private var stage: String = "Seed"
                let stages = ["Seed", "Sprout", "Flower"]
                var body: some View {
                    VStack {
                        Text(stages[stage.lowercased().index(of: "seed") ?? 0])
                        Button("Grow") { stage = stages[(stages.index(of: stage)! + 1) % stages.count] }
                    }
                }
            }
            """#
        let result = try XCTUnwrap(Kiln.validateIsolated(modelReply))
        XCTAssertFalse(result.isValid)
        XCTAssertTrue(result.errors.contains { $0.contains("one character") && $0.contains("range(of:)") }, "\(result.errors)")
        let fixed = modelReply.replacingOccurrences(of: #"stages[stage.lowercased().index(of: "seed") ?? 0]"#, with: "stage")
        let state = KilnInteraction.run(fixed, steps: [.expect("Seed"), .press("Grow"), .reopen, .expect("Sprout")])
        XCTAssertNil(state.problem)
        XCTAssertEqual(state.passed, 4)
    }

    func testStringLookupUsesGraphemeOffsets() async throws {
        let app = #"""
            import SwiftUI
            struct ContentView: View {
                let label = "A🌤️B🌤️"
                var body: some View {
                    VStack {
                        Text("first \(label.firstIndex(of: "🌤️") ?? -1)")
                        Text("last \(label.lastIndex(of: "🌤️") ?? -1)")
                        Text("missing \(label.firstIndex(of: "Q") ?? -1)")
                    }
                }
            }
            """#
        let state = KilnInteraction.run(app, steps: [.expect("first 1"), .expect("last 3"), .expect("missing -1")])
        XCTAssertNil(state.problem, "\(state.text)")
        XCTAssertEqual(state.passed, 3)
    }

    func testRecoverableCollectionAndArithmeticErrors() async throws {
        for expression in [
            #""hi".firstIndex(of: "")"#,
            #""hi".prefix(-1)"#,
            #""name".dropLast(-1)"#,
            #""roll".hasSuffix()"#,
            #""one,two".split(separator: ",", maxSplits: -1)"#,
            #"String(repeating: "a", count: -1)"#,
            #"Array(repeating: 1, count: -1)"#,
            #"[Int](repeating: 1, count: -3)"#,
            #"String(format: "%d:%02d", 1)"#,
            #"stride(from: 0, through: 3, by: 0)"#,
            #"pow(2)"#,
            #"[1, 2].suffix(-1)"#,
            #"[1, 2].contains()"#,
            #"[1, 2].reduce(into: 0)"#,
            #"(7).quotientAndRemainder(dividingBy: 0)"#
        ] {
            let source = """
                import SwiftUI
                struct ContentView: View {
                    var body: some View { Text(String(\(expression))) }
                }
                """
            let result = try XCTUnwrap(Kiln.validateIsolated(source), expression)
            XCTAssertFalse(result.isValid, expression)
            XCTAssertFalse(result.errors.isEmpty, expression)
        }
    }

    func testInvalidButtonActionsDoNotChangeTheHost() async {
        for action in ["items.swapAt(-1, 0)", "items.swapAt(1)", "items.removeFirst(-1)",
                       "items.removeSubrange(2..<1)", "items.removeLast(-1)"] {
            let source = """
                import SwiftUI
                struct ContentView: View {
                    @State private var items = [1, 2]
                    var body: some View {
                        VStack {
                            Text(String(items.count))
                            Button("Update") { \(action) }
                        }
                    }
                }
                """
            XCTAssertEqual(KilnInteraction.run(source, steps: [.press("Update")]).problem, .runtime, action)
        }
    }

    func testInvalidNumberBoundsDoNotStartAnUnboundedLoop() async throws {
        let program = try KInterpreter(program: KEParser.parse(""))
        XCTAssertThrowsError(try program.sequence(.range(.int(Int.min), .int(Int.max), closed: true)))
        XCTAssertThrowsError(try program.sequence(.range(.double(0), .double(.greatestFiniteMagnitude), closed: true)))
        XCTAssertEqual(try program.sequence(.range(.int(2), .int(4), closed: true)).map(\.asInt), [2, 3, 4])
        XCTAssertThrowsError(try program.arithmetic("/", .int(Int.min), .int(-1), 12))
        XCTAssertThrowsError(try program.arithmetic("%", .int(Int.min), .int(-1), 14))
        XCTAssertEqual(try program.arithmetic("/", .int(17), .int(3), 16).asInt, 5)
    }

    func testStridesAndMathFromGeneratedForms() async throws {
        let program = try KInterpreter(program: KEParser.parse(""))
        func series(_ start: KV, _ end: KV, _ step: KV, inclusive: Bool = true) throws -> [KV] {
            try KBuiltins.callGlobalValues("stride", [start, end, step], ["from", inclusive ? "through" : "to", "by"], program, 4).asArray ?? []
        }
        XCTAssertEqual(try series(.int(5), .int(1), .int(-2)).map(\.asInt), [5, 3, 1])
        XCTAssertEqual(try series(.double(0.5), .int(2), .double(0.5), inclusive: false).map(\.asDouble), [0.5, 1, 1.5])
        XCTAssertEqual(try series(.int(.max - 1), .int(.max), .int(2)).map(\.asInt), [Int.max - 1])
        XCTAssertThrowsError(try series(.int(1), .int(10), .int(0)))
        XCTAssertThrowsError(try series(.double(.infinity), .int(10), .int(1)))
        XCTAssertThrowsError(try series(.double(3), .int(10), .double(.leastNonzeroMagnitude)))
        for name in ["pow", "atan2", "hypot", "fmod", "zip"] {
            XCTAssertThrowsError(try KBuiltins.callGlobalValues(name, [.int(2)], [nil], program, 1), name)
        }
    }

    func testFormatKeepsTheClockAndRatingsReadable() async throws {
        let program = try KInterpreter(program: KEParser.parse(""))
        let clock = try KBuiltins.format("⏱ %02d:%02d • %@ %.1f%%", [.int(3), .int(30), .string("Score"), .double(89.25)], program)
        XCTAssertEqual(clock, "⏱ 03:30 • Score 89.2%")
        XCTAssertEqual(try KBuiltins.format("%lld %02X %s", [.int(.max), .int(15), .string("Books")], program), "\(Int.max) 0F Books")
        for fmt in ["%d:%d", "%", "%.1000f", "%9999d", "%d%"] {
            XCTAssertThrowsError(try KBuiltins.format(fmt, [.int(2)], program), fmt)
        }
        XCTAssertThrowsError(try KBuiltins.format("%d", [.double(.nan)], program))
    }

    func testWholeNumberConversionPreservesTruncation() async {
        XCTAssertEqual(KV.double(-3.75).asInt, -3)
        XCTAssertEqual(KV.double(2.99).asInt, 2)
        XCTAssertNil(KV.double(Double.greatestFiniteMagnitude).asInt)
        XCTAssertNil(KV.double(.infinity).asInt)
        XCTAssertNil(KV.double(.nan).asInt)
    }
}
