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

    func testLabelsMayBeginOrEndWithPunctuationButCannotMatchPartOfAWord() async {
        let result = KilnInteraction.run(source, steps: [
            .type("Check #status. Ready? ✓", field: 0),
            .expect("#status"), .expect("Ready?"), .expect("✓"),
            .absent("Ready? later"), .absent("eady?"), .absent("stat"), .absent("tal")
        ])
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.passed, 8)
    }

    func testNumberExtractionRespectsSignsGroupingFractionsAndTokenBoundaries() async {
        func reading(_ text: String, _ value: Double) -> KilnInteraction.Problem? {
            KilnInteraction.run(source, steps: [.type(text, field: 0), .number(value)]).problem
        }
        XCTAssertNil(reading("Total $2,500.75", 2500.75))
        XCTAssertNil(reading("Score −6", -6))
        XCTAssertNil(reading("Balance -6", -6))
        XCTAssertEqual(reading("Balance -6", 6), .mismatch)
        XCTAssertNil(reading("Half .5", 0.5))
        XCTAssertNil(reading("Result 0.30000000000000004", 0.3))
        XCTAssertEqual(reading("Result 0.3001", 0.3), .mismatch)
        XCTAssertNil(reading("Cost 4.2e3", 4200))
        XCTAssertEqual(reading("Cost 4.2e3", 3), .mismatch)
        XCTAssertEqual(reading("Level5", 5), .mismatch)
        XCTAssertEqual(reading("3,4", 34), .mismatch)
        XCTAssertEqual(reading("3,4", 4), .mismatch)
        XCTAssertNil(reading("Numbers 3, 4", 4))
        XCTAssertEqual(reading("Invalid", .infinity), .limit)
    }

    func testActionBeforeLabelAndSystemImageButtonsFollowRenderer() async {
        let choices = [
            #"Button { n += 2 } label: { Text("Add tile") }"#,
            #"Button(action: { n += 2 }) { Text("Add tile") }"#,
            #"Button("Add tile", systemImage: "plus") { n += 2 }"#,
            #"Button("Add tile", action: { n += 2 })"#
        ]
        for button in choices {
            let code = source.replacingOccurrences(of: #"Button("Add tile") { n += 2 }"#, with: button)
            let result = KilnInteraction.run(code, steps: [.number(1), .press("Add tile"), .number(3), .reopen, .number(3)])
            XCTAssertNil(result.problem, button)
            XCTAssertEqual(result.passed, 5, button)
            XCTAssertTrue(result.fullyObserved, button)
        }
    }

    func testRootAppearanceRunsOnceAndCanExposeAnUnintendedReset() async {
        let code = source.replacingOccurrences(of: "\n    }\n}", with: ".padding().onAppear { n = 5 }\n    }\n}")
        let result = KilnInteraction.run(code, steps: [.number(5), .press("Add tile"), .number(7), .reopen, .number(5)])
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.passed, 5)
        XCTAssertTrue(result.fullyObserved)
        let reset = KilnInteraction.run(code, steps: [.press("Add tile"), .reopen, .number(7)])
        XCTAssertEqual(reset.problem, .mismatch)
        let nested = source.replacingOccurrences(of: "Text(name)", with: "Text(name).onAppear { n = 5 }")
        XCTAssertFalse(KilnInteraction.run(nested, steps: []).fullyObserved)
        let async = code.replacingOccurrences(of: ".onAppear", with: ".task")
        XCTAssertFalse(KilnInteraction.run(async, steps: []).fullyObserved)
    }

    func testDisabledButtonStopsAtTheBoundAndRemembersIt() async {
        let code = source.replacingOccurrences(of: "n += 2 }", with: "n += 2 }.disabled(n >= 3)")
        let result = KilnInteraction.run(code, steps: [.press("Add tile"), .number(3), .press("Add tile"),
            .number(3), .reopen, .press("Add tile"), .number(3)])
        XCTAssertTrue(result.fullyObserved)
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.passed, 7)
        XCTAssertEqual(result.disabledButtons, ["Add tile"])
        XCTAssertEqual(result.ignoredPresses, 2)
        let wrong = KilnInteraction.run(code, steps: [.press("Add tile"), .press("Add tile"), .number(5)])
        XCTAssertEqual(wrong.problem, .mismatch)
    }

    func testParentBlocksInputEvenWhenChildIsEnabled() async {
        let view = source.replacingOccurrences(of: "n += 2 }", with: "n += 2 }.disabled(false)")
        for modifier in [".disabled(true)", ".allowsHitTesting(false)"] {
            let code = view.replacingOccurrences(of: "\n    }\n}", with: modifier + "\n    }\n}")
            let result = KilnInteraction.run(code, steps: [.press("Add tile"), .number(1), .type("Hidden", field: 0)])
            XCTAssertEqual(result.problem, .disabledControl)
            XCTAssertEqual(result.ignoredPresses, 1)
            XCTAssertEqual(result.passed, 2)
            XCTAssertTrue(result.fullyObserved)
            XCTAssertEqual(result.disabledButtons, ["Add tile", "Keep"])
            XCTAssertEqual(result.savedFields, 0)
        }
    }

    func testDisabledFieldsKeepTheirIndexAndCanBecomeEnabled() async {
        let code = source.replacingOccurrences(of: "text: $draft)", with: "text: $draft).disabled(n == 1)")
        XCTAssertEqual(KilnInteraction.run(code, steps: [.type("No", field: 0)]).problem, .disabledControl)
        let allowed = KilnInteraction.run(code, steps: [.press("Add tile"), .type("Yes", field: 0), .expect("Yes")])
        XCTAssertNil(allowed.problem)
        XCTAssertTrue(allowed.fullyObserved)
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

    func testControlsInsideAdaptiveAndExplicitGridsSurviveRelaunch() async {
        let layouts = [
            "LazyVGrid(columns: [GridItem(.adaptive(minimum: 230))])",
            "LazyHGrid(rows: [GridItem(.flexible())])", "LazyHStack", "GroupBox"
        ]
        for layout in layouts {
            let grid = source.replacingOccurrences(of: "VStack {", with: layout + " {")
            let run = KilnInteraction.run(grid, steps: [
                .press("Add tile"), .type("Orbit", field: 0), .press("Keep"), .reopen,
                .expect("Orbit"), .number(3), .absent("missing value")
            ])
            XCTAssertEqual(run.passed, 7, layout)
            XCTAssertNil(run.problem, layout)
            XCTAssertTrue(run.fullyObserved, layout)
        }
        let nested = source.replacingOccurrences(of: "VStack {", with: "Grid { GridRow {")
            .replacingOccurrences(of: "Text(\"Keep\") }", with: "Text(\"Keep\") } }")
        let run = KilnInteraction.run(nested, steps: [.press("Add tile"), .number(3)])
        XCTAssertEqual(run.passed, 2)
        XCTAssertTrue(run.fullyObserved)
        let locked = nested.replacingOccurrences(of: "Text(\"Keep\") } }", with: "Text(\"Keep\") } }.disabled(true)")
        let disabled = KilnInteraction.run(locked, steps: [.press("Add tile"), .number(1)])
        XCTAssertEqual(disabled.ignoredPresses, 1)
        XCTAssertEqual(disabled.passed, 2)
    }

    func testPagePickerUsesRealTagsAndNeverConfusesHiddenPagesWithSelection() async {
        let code = #"""
        import SwiftUI
        struct ContentView: View {
            @State private var page = 10
            @AppStorage("idea") var note = ""
            var body: some View {
                VStack {
                    Picker("Page", selection: $page) {
                        Text("Main").tag(10)
                        Text("Journal").tag(42)
                    }.pickerStyle(.segmented)
                    if page == 10 {
                        Label("Welcome", systemImage: "heart")
                    } else {
                        TextEditor(text: $note)
                        Text("Kept " + note)
                    }
                }
            }
        }
        """#
        let actions: [KilnInteraction.Step] = [
            .expect("Welcome"), .choose(1, picker: 0), .expect("Kept"), .type("Orbit", field: 0),
            .expect("Kept Orbit"), .reopen, .expect("Welcome"), .choose(1, picker: 0), .expect("Kept Orbit")
        ]
        let result = KilnInteraction.run(code, steps: actions)
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.passed, actions.count)
        XCTAssertEqual(KilnInteraction.run(code, steps: [.type("x", field: 0)]).problem, .missingControl)
        XCTAssertEqual(KilnInteraction.run(code, steps: [.choose(2, picker: 0)]).problem, .missingControl)
        let locked = code.replacingOccurrences(of: ".pickerStyle(.segmented)", with: ".disabled(true)")
        XCTAssertEqual(KilnInteraction.run(locked, steps: [.choose(1, picker: 0)]).problem, .disabledControl)
        for edit in ["", ".tag(10)", ".tag(\"42\")", ".tag(42).disabled(true)"] {
            let bad = code.replacingOccurrences(of: ".tag(42)", with: edit)
            XCTAssertEqual(KilnInteraction.run(bad, steps: [.choose(1, picker: 0)]).problem, .unsupported)
        }
    }

    func testDecorativeShapeDoesNotHideToggleOutputButCustomLayersRemainUnobserved() async {
        let light = #"""
        import SwiftUI
        struct ContentView: View {
            @State private var active = false
            var body: some View {
                VStack {
                    Circle().fill(active ? Color.orange : Color.gray)
                    Text(active ? "Busy" : "Ready")
                    Toggle("Availability", isOn: $active)
                }
            }
        }
        """#
        let result = KilnInteraction.run(light, steps: [.expect("Ready"), .toggle(0), .absent("Ready"), .expect("Busy")])
        XCTAssertEqual(result.passed, 4)
        XCTAssertTrue(result.fullyObserved)
        for name in ["background", "overlay"] {
            let layered = light.replacingOccurrences(of: "Circle()", with: "Circle().\(name) { Text(\"Ghost\") }")
            XCTAssertEqual(KilnInteraction.run(layered, steps: [.absent("Ghost")]).problem, .unsupported)
        }
    }

    func testUnknownContainersDoNotPassNegativeAssertions() async {
        let unknown = source.replacingOccurrences(of: "VStack {", with: "TabView {")
        let check = KilnInteraction.run(unknown, steps: [.absent("Winter")])
        XCTAssertEqual(check.problem, .unsupported)
        XCTAssertFalse(check.fullyObserved)
    }

    func testDeletingTheFinalItemSavesAnEmptyString() async {
        let source = #"""
        import SwiftUI
        struct ContentView: View {
            @AppStorage("data") var raw = "82,45"
            var values: [Int] {
                raw.components(separatedBy: ",").compactMap { Int($0) }
            }
            var body: some View {
                VStack {
                    Text(raw.isEmpty ? "No entries" : raw)
                    Button("Remove") {
                        raw = values.dropLast().map { String($0) }.joined(separator: ",")
                    }
                }
            }
        }
        """#
        let result = KilnInteraction.run(source, steps: [
            .press("Remove"), .expect("82"), .press("Remove"), .expect("No entries"),
            .reopen, .expect("No entries"), .absent("82")
        ])
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.passed, 7)
    }

    func testInteractionsOpenBoundedRepeatedRowsAndRespectAmbiguity() async {
        let source = #"""
        import SwiftUI
        struct ContentView: View {
            @State var selected = ""
            let names = ["Aster", "Yucca", "Juniper"]
            var body: some View {
                VStack {
                    ForEach(names.indices, id: \.self) { i in
                        Text(names[i])
                        Button("Pick") { selected = names[i] }
                    }
                    Text("Selected " + selected)
                }
            }
        }
        """#
        let result = KilnInteraction.run(source, steps: [
            .expect("Aster"), .expect("Juniper"), .pressItem("Pick", occurrence: 1), .expect("Selected Yucca")
        ])
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.passed, 4)
        XCTAssertEqual(KilnInteraction.run(source, steps: [.press("Pick")]).problem, .ambiguousControl)
        XCTAssertEqual(KilnInteraction.run(source, steps: [.pressItem("Pick", occurrence: -1)]).problem, .missingControl)
        let tooMany = source.replacingOccurrences(of: "names.indices", with: "0..<100")
        XCTAssertEqual(KilnInteraction.run(tooMany, steps: [.absent("Juniper")]).problem, .unsupported)
    }

    func testSliderAndTogglePersistAndDoNotAcceptInvalidValues() async {
        let code = #"""
        import SwiftUI
        struct ContentView: View {
            @AppStorage("x") var amount = 0.0
            @AppStorage("f") var enabled = true
            var body: some View {
                VStack {
                    Toggle("Editable", isOn: $enabled)
                    Slider(value: $amount, in: 0...100, step: 5).disabled(!enabled)
                    Text(enabled ? "Edit" : "Locked")
                    Text(String(amount))
                }
            }
        }
        """#
        let run = KilnInteraction.run(code, steps: [
            .moveSlider(43, index: 0), .number(45), .toggle(0), .expect("Locked"),
            .reopen, .expect("Locked"), .number(45), .moveSlider(30, index: 0)
        ])
        XCTAssertEqual(run.passed, 7)
        XCTAssertEqual(run.problem, .disabledControl)
        let exact = KilnInteraction.run(code, steps: [
            .expect("Editable"), .expect("Edit"), .absent("Locked"), .moveSlider(25, index: 0),
            .toggle(0), .expect("Locked"), .absent("Edit"), .number(25), .reopen, .number(25)
        ])
        XCTAssertEqual(exact.passed, 10)
        XCTAssertTrue(exact.fullyObserved)
        let custom = code.replacingOccurrences(of: #"Toggle("Editable", isOn: $enabled)"#,
                                               with: #"Toggle(isOn: $enabled) { Text("Advanced") }"#)
        let unknown = KilnInteraction.run(custom, steps: [.absent("Advanced")])
        XCTAssertFalse(unknown.fullyObserved)
        XCTAssertEqual(unknown.problem, .unsupported)
        for edit in ["-1", "0", "0.0000001", "101"] {
            let bad = code.replacingOccurrences(of: "step: 5", with: "step: " + edit)
            XCTAssertEqual(KilnInteraction.run(bad, steps: [.moveSlider(2, index: 0)]).problem, .missingControl)
        }
        XCTAssertEqual(KilnInteraction.run(code, steps: [.moveSlider(.nan, index: 0)]).problem, .unsupported)
        XCTAssertEqual(KilnInteraction.run(code, steps: [.moveSlider(110, index: 0)]).problem, .unsupported)
    }

    func testStyledViewsKeepSeparateLimitsOnBodiesAndModifiers() {
        func sample(_ line: String, count: Int) -> KilnInteraction.Result {
            let source = """
            import SwiftUI
            struct ContentView: View {
                var body: some View {
                    VStack {
                        \(String(repeating: line + "\n", count: count))
                        Text("Reached the end")
                    }
                }
            }
            """
            return KilnInteraction.run(source, steps: [.expect("Reached the end"), .reopen, .expect("Reached the end")])
        }
        let label = #"Text("Field").font(.body).bold().accessibilityIdentifier("item")"#
        let valid = sample(label, count: 50)
        XCTAssertEqual(valid.passed, 3)
        XCTAssertTrue(valid.fullyObserved)
        XCTAssertNil(valid.problem)
        XCTAssertEqual(sample(label + ".padding(8).padding(4).padding(2)", count: 50).problem, .limit)
        XCTAssertEqual(sample("Spacer()", count: 181).problem, .limit)
        XCTAssertEqual(sample(#"Text("A")"#, count: 81).problem, .limit)
        XCTAssertEqual(sample("Spacer()" + String(repeating: ".padding(4)", count: 44), count: 1).problem, .limit)
    }
}
