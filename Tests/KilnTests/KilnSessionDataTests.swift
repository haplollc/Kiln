import XCTest
@testable import Kiln

@MainActor
final class KilnSessionDataTests: XCTestCase {
    func testPerAppDataSurvivesRoundTripWithoutCrossingSessions() async throws {
        var writes = 0
        var stored = KilnSessionData()
        let isolated = KilnNetworkSession(approve: { _ in false })
        let active = KilnNetworkSession(data: stored, onChange: { stored = $0; writes += 1 },
                                        onStorageLimit: { XCTFail("Small values must fit") }, approve: { _ in false })
        active.setPreference(3, forKey: "kiln.app.count")
        active.setPreference(true, forKey: "kiln.active")
        active.setPreference(1.5, forKey: "kiln.rating")
        active.setPreference("library", forKey: "kiln.tag")
        active.setPreference("library", forKey: "kiln.tag")
        XCTAssertEqual(writes, 4)
        XCTAssertNil(isolated.preference("kiln.app.count"))
        isolated.setPreference(22, forKey: "kiln.app.count")
        XCTAssertEqual(active.preference("kiln.app.count") as? Int, 3)
        active.cancel()
        active.setPreference("late", forKey: "kiln.tag")
        XCTAssertNil(active.preference("kiln.tag"))
        XCTAssertEqual(writes, 4)
        let encoded = try JSONEncoder().encode(stored)
        let copy = try JSONDecoder().decode(KilnSessionData.self, from: encoded)
        XCTAssertEqual(stored, copy)
        let next = KilnNetworkSession(data: copy, onChange: { stored = $0 },
                                      onStorageLimit: { XCTFail() }, approve: { _ in false })
        XCTAssertEqual(next.preference("kiln.app.count") as? Int, 3)
        XCTAssertEqual(next.preference("kiln.active") as? Bool, true)
        XCTAssertEqual(next.preference("kiln.rating") as? Double, 1.5)
        XCTAssertEqual(next.preference("kiln.tag") as? String, "library")
        next.setPreference(nil, forKey: "kiln.tag")
        XCTAssertNil(stored.values["kiln.tag"])
        isolated.cancel()
        next.cancel()
    }

    func testInterpretedBindingUsesSnapshotAndCannotWriteAfterDismissal() async throws {
        let code = """
        import SwiftUI
        struct ContentView: View {
            @AppStorage("tally") var total = 0
            @State var draft = ""
            var body: some View { Text("\\(total)") }
        }
        """
        var data = KilnSessionData()
        func mount() throws -> (KilnNetworkSession, KViewStorage) {
            let client = KilnNetworkSession(data: data, onChange: { data = $0 },
                                            onStorageLimit: { XCTFail() }, approve: { _ in false })
            let render = try KilnEngine.compile(code, network: client)
            let storage = KViewStorage()
            let root = try KilnEngine.rootViews(render.root, render.interp)
            guard case .custom(let s) = root.first?.kind else { throw CocoaError(.coderInvalidValue) }
            storage.prepare(s, render.interp)
            return (client, storage)
        }
        let first = try mount()
        let tally = try XCTUnwrap(first.1.box("total"))
        tally.value = .int(17)
        first.1.box("draft")?.value = .string("transient")
        XCTAssertEqual(data.values, ["kiln.app.tally": .integer(17)])
        first.0.cancel()
        tally.value = .int(18)
        let second = try mount()
        defer { second.0.cancel() }
        XCTAssertEqual(second.1.box("total")?.value, .int(17))
        XCTAssertEqual(second.1.box("draft")?.value, .string(""))
    }

    func testExplicitTypeSurvivesFirstWriteReopenAndNil() async throws {
        let code = """
        import SwiftUI
        struct ContentView: View {
            @AppStorage("count") private var count: Int?
            @AppStorage("ratio") private var ratio: Double?
            @AppStorage("flag") private var flag: Bool?
            @AppStorage("nickname") private var nickname: String?
            @AppStorage("initial") private var initial: Int
            var body: some View { Text("Sample") }
        }
        """
        var data = KilnSessionData()
        func mount() throws -> (KilnNetworkSession, KViewStorage) {
            let client = KilnNetworkSession(data: data, onChange: { data = $0 },
                onStorageLimit: { XCTFail("Tiny sample should fit") }, approve: { _ in false })
            let render = try KilnEngine.compile(code, network: client)
            let storage = KViewStorage()
            let root = try KilnEngine.rootViews(render.root, render.interp)
            guard case .custom(let s) = root.first?.kind else { throw CocoaError(.coderInvalidValue) }
            storage.prepare(s, render.interp)
            return (client, storage)
        }
        let values: [(String, KV)] = [("count", .int(45)), ("ratio", .double(3.5)),
            ("flag", .bool(true)), ("nickname", .string("Ink")), ("initial", .int(19))]
        let first = try mount()
        for (key, value) in values {
            let box = try XCTUnwrap(first.1.box(key))
            box.value = value
            XCTAssertEqual(box.value, value, key)
        }
        first.0.cancel()
        let next = try mount()
        for (key, value) in values {
            let box = try XCTUnwrap(next.1.box(key))
            XCTAssertEqual(box.value, value, key)
            box.value = .nilValue
            if key != "initial" { XCTAssertTrue(box.value.isNil) }
        }
        XCTAssertEqual(data.values, ["kiln.app.initial": .integer(19)])
        next.0.cancel()
        let last = try mount()
        defer { last.0.cancel() }
        XCTAssertEqual(try XCTUnwrap(last.1.box("count")).value, .nilValue)
        XCTAssertEqual(try XCTUnwrap(last.1.box("initial")).value, .int(19))
    }

    func testStorageQuotasAreAtomicAndCorruptSnapshotsAreRejected() async throws {
        var denied = 0
        var stored = KilnSessionData()
        let session = KilnNetworkSession(data: stored, onChange: { stored = $0 },
                                        onStorageLimit: { denied += 1 }, approve: { _ in false })
        defer { session.cancel() }
        let big = String(repeating: "a", count: 65_536)
        session.setPreference(big, forKey: "kiln.one")
        session.setPreference(big, forKey: "kiln.two")
        session.setPreference(big + "!", forKey: "kiln.one")
        session.setPreference("private", forKey: "outside")
        session.setPreference(Double.infinity, forKey: "kiln.number")
        session.setPreference(2, forKey: "kiln." + String(repeating: "x", count: 2048))
        XCTAssertEqual(denied, 5)
        XCTAssertEqual(stored.values.count, 1)
        XCTAssertEqual(stored.values["kiln.one"], .text(big))
        for i in 1...128 { session.setPreference(i, forKey: "kiln.\(i)") }
        XCTAssertEqual(stored.values.count, 128)
        XCTAssertEqual(denied, 6)
        session.setPreference(2, forKey: "kiln.1")
        XCTAssertEqual(stored.values["kiln.1"], .integer(2))
        let corrupt = try JSONEncoder().encode(["other": KilnSessionData.Value.text("no")])
        XCTAssertThrowsError(try JSONDecoder().decode(KilnSessionData.self, from: corrupt))
    }

    func testIsolatedProbeNeverUsesTheHostOrLegacyStorage() async throws {
        let name = "qa." + UUID().uuidString
        let key = "kiln." + name
        let defaults = UserDefaults.standard
        defaults.set("original", forKey: key)
        defer { defaults.removeObject(forKey: key) }
        let probe = try XCTUnwrap(Kiln.validateIsolated("""
            import SwiftUI
            struct ContentView: View {
                var body: some View {
                    Button("Save") { UserDefaults.standard.set("test", forKey: "\(name)") }
                }
            }
            """))
        XCTAssertTrue(probe.isValid, "\(probe.errors)")
        XCTAssertEqual(defaults.string(forKey: key), "original")
        XCTAssertNil(Kiln.validateIsolated("Storage.save()"))
    }
}
