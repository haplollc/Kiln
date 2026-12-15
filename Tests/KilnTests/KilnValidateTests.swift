//
//  KilnValidateTests.swift
//  KilnTests
//
//  Tests for the `Kiln.validate` probe — the deep native-app validation that
//  eagerly renders + exercises generated apps instead of trusting the vacuous
//  "parsed and produced a view wrapper" check.
//

import XCTest
@testable import Kiln

@MainActor
final class KilnValidateTests: XCTestCase {

    // A complete, working app validates clean.
    func testGoodTodoAppIsValid() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            @State private var items = ["Buy groceries", "Walk the dog"]
            @State private var newItem = ""
            var body: some View {
                VStack {
                    Text("To-Do").font(.largeTitle)
                    ForEach(items, id: \\.self) { item in
                        Text(item)
                    }
                    Button("Add") { items.append("task") }
                }
            }
        }
        """
        let v = Kiln.validate(src)
        XCTAssertTrue(v.hasView)
        XCTAssertTrue(v.renderedContent, "expected visible content")
        XCTAssertTrue(v.errors.isEmpty, "unexpected errors: \(v.errors)")
        XCTAssertTrue(v.isValid)
    }

    // A game that draws via GameCanvas + advances on tick validates clean, and
    // firing onTick many times must not hang (bounded fuel).
    func testGameCanvasWithTickIsValid() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            @State private var x = 100.0
            @State private var vx = 5.0
            var body: some View {
                GameCanvas([["type": "circle", "x": x, "y": 200.0, "r": 20.0, "color": "lime"]])
                    .onTick(0.1) {
                        x = x + vx
                        if x > 300.0 { vx = -5.0 }
                        if x < 20.0 { vx = 5.0 }
                    }
            }
        }
        """
        let v = Kiln.validate(src)
        XCTAssertTrue(v.renderedContent)
        XCTAssertTrue(v.errors.isEmpty, "unexpected errors: \(v.errors)")
    }

    // A body that returns nothing visible is caught as a blank screen — the exact
    // failure the old errors+hasView check missed.
    func testBlankBodyIsCaught() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            var body: some View {
                VStack {
                    EmptyView()
                }
            }
        }
        """
        let v = Kiln.validate(src)
        XCTAssertFalse(v.renderedContent, "a body with no visible content must not read as rendered")
        XCTAssertFalse(v.isValid)
    }

    // A GameCanvas whose shape helper is broken (calls an undefined function)
    // renders a blank canvas AND reports the runtime error — old check passed it.
    func testBrokenHelperReportsError() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            var body: some View {
                GameCanvas(cells())
            }
            func cells() -> [[String: Double]] {
                var shapes = [["type": "rect", "x": 0.0, "y": 0.0, "w": 50.0, "h": 50.0, "color": "red"]]
                shapes.append(makeMissingShape())
                return shapes
            }
        }
        """
        let v = Kiln.validate(src)
        XCTAssertTrue(!v.errors.isEmpty || !v.warnings.isEmpty,
                      "expected the undefined makeMissingShape() to be reported; errors=\(v.errors) warnings=\(v.warnings)")
    }

    // An infinite recursion must terminate via the call-depth / fuel guard, not
    // hang the test, and must be reported.
    func testInfiniteRecursionIsBounded() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            var body: some View {
                Text(spin())
            }
            func spin() -> String {
                return spin()
            }
        }
        """
        let v = Kiln.validate(src, fuel: 100_000)
        XCTAssertFalse(v.errors.isEmpty, "runaway recursion should be reported")
    }

    func testInvalidGeneratedStorageReturnsAnActionableError() throws {
        let result = try XCTUnwrap(Kiln.validateIsolated("""
        import SwiftUI
        struct ContentView: View {
            @State var available = 6
            @AppStorage("previous") private var previous: Int? { return previous }
            var body: some View {
                VStack {
                    Text("Available: \\(available)")
                    Button("Undo") {
                        if let previous = previous { available = previous }
                    }
                }
            }
        }
        """))
        XCTAssertFalse(result.isValid)
        XCTAssertTrue(result.errors.contains { $0.contains("previous") && $0.contains("stored property") }, "\(result.errors)")
    }

    func testRecursivePropertiesReturnErrorsInsteadOfExhaustingTheStack() throws {
        let declarations = [
            "var item: Int { return item }",
            "var item: Int { count }; var count: Int { item }",
            "var item: Int { Self.first }; static var first: Int { Self.first }",
            "var item: Int { self.item }",
            "var item: Int { read() }; func read() -> Int { item }",
            "var item: Int { var inner: Int { inner }; return inner }"
        ]
        for declaration in declarations {
            let result = try XCTUnwrap(Kiln.validateIsolated("""
            import SwiftUI
            struct ContentView: View {
                \(declaration)
                var body: some View { Text("Value: \\(item)") }
            }
            """))
            XCTAssertFalse(result.isValid, declaration)
            XCTAssertTrue(result.errors.contains { $0.contains("recursion") }, "\(declaration) \(result.errors)")
        }
    }

    func testRecursiveInitializersAndWriteBacksAlsoStop() throws {
        let cases = [
            ("", "var item: Int { get { 7 } set { item = newValue } }; var answer: Int { item = 2; return item }"),
            ("", "var item = 0 { didSet { item = 3 } }; var answer: Int { item = 2; return item }"),
            ("", "static let first: Int = Self.first; var answer: Int { Self.first }"),
            ("var loop: Int { loop }", "var answer: Int { loop }"),
            ("class Chain { var link = Chain() }", "var answer: Int { let value = Chain(); return 0 }")
        ]
        for (outside, inside) in cases {
            let result = try XCTUnwrap(Kiln.validateIsolated("""
            import SwiftUI
            \(outside)
            struct ContentView: View {
                \(inside)
                var body: some View { Text("Answer: \\(answer)") }
            }
            """))
            XCTAssertFalse(result.isValid)
            XCTAssertTrue(result.errors.contains { $0.contains("recursion") }, "\(inside) \(result.errors)")
        }
    }

    func testSeparatePropertyReadsDoNotConsumeTheDepthBudget() throws {
        let result = try XCTUnwrap(Kiln.validateIsolated("""
        import SwiftUI
        struct ContentView: View {
            var start: Int { 7 }
            var answer: Int {
                var number = 0
                for _ in 0..<240 { number += start }
                return number
            }
            var body: some View { Text("Answer \\(answer)") }
        }
        """))
        XCTAssertTrue(result.isValid, "\(result.errors)")
    }

    // A huge for-range in an onTick handler must be capped, not freeze.
    func testHugeRangeIsCapped() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            @State private var total = 0
            var body: some View {
                Text("Sum \\(total)")
                    .onTick(0.1) {
                        for i in 0..<100000000 {
                            total = total + 1
                        }
                    }
            }
        }
        """
        let v = Kiln.validate(src, fuel: 500_000)
        XCTAssertFalse(v.errors.isEmpty, "an unbounded loop should be reported as runaway")
    }

    // An unsupported container view (List/Form/TabView/…) parses to a dropped
    // no-op and renders blank — the probe must call it out with a fix-it, even
    // when a sibling view draws something (so it wouldn't read as blank).
    func testUnsupportedContainerReported() {
        let src = """
        import SwiftUI
        struct ContentView: View {
            @State private var items = ["a", "b", "c"]
            var body: some View {
                VStack {
                    Text("My List")
                    List {
                        ForEach(items, id: \\.self) { item in Text(item) }
                    }
                }
            }
        }
        """
        // The modern engine renders List with real SwiftUI (it used to be flagged).
        let v = Kiln.validate(src)
        XCTAssertTrue(v.isValid, "List should validate cleanly now; errors=\(v.errors)")
    }

    // Parse-level failure still reports (no view produced).
    func testNoContentViewReported() {
        let src = "import SwiftUI\nlet x = 5"
        let v = Kiln.validate(src)
        XCTAssertFalse(v.hasView)
        XCTAssertFalse(v.errors.isEmpty)
    }
}
