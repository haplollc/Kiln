import Foundation
import XCTest
@testable import Kiln

@MainActor
final class KilnRequestTests: XCTestCase {
    private func run(_ body: String, network: KilnNetworkSession, setup: String = "") async throws -> KInterpreter {
        let program = try KEParser.parse("""
        import Foundation
        \(setup)
        func run() async {
            \(body)
        }
        """)
        let interpreter = try KInterpreter(program: program, network: network)
        let run = try XCTUnwrap(interpreter.functions["run"]?.first)
        await interpreter.performAsync(KFunction(.user(run, interpreter.globalEnv, nil)))
        return interpreter
    }

    func testOptionalSessionToolsSuspendAndPassOnlyExplicitInputs() async throws {
        var seen: [KilnNetworkSession.ToolCall] = []
        let session = KilnNetworkSession(approve: { _ in XCTFail("Unexpected URL"); return false })
        session.onTool = { item in
            seen.append(item)
            await Task.yield()
            switch item {
            case .lookup: return "Three stories"
            case .ask: return "Local draft"
            }
        }
        let engine = try await run("""
        print("started")
        do {
            let stories = try await Haplo.lookup("news", query: "technology")
            print(stories)
            let text = try await AI.ask("Write two ideas", context: stories)
            print(text)
        } catch {
            print("failed")
        }
        """, network: session)
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(seen, [.lookup(provider: "news", query: "technology"),
                              .ask(instruction: "Write two ideas", context: "Three stories")])
        XCTAssertEqual(engine.console.split(separator: "\n"), ["started", "Three stories", "Local draft"])
    }

    func testModelAccessIsNotGlobalAndRequiresAnEnabledReviewedSession() async throws {
        let source = """
        do {
            let result = try await AI.ask("Example")
            print(result)
        } catch {
            print("declined")
        }
        """
        let allowed = KilnNetworkSession(approve: { _ in false })
        allowed.onTool = { _ in "Private result" }
        let absent = KilnNetworkSession(approve: { _ in true })
        let noReview = KilnNetworkSession()
        noReview.onTool = { _ in XCTFail("Open session can't call host tools"); return "" }
        for session in [absent, noReview] {
            let interpreter = try await run(source, network: session)
            XCTAssertEqual(interpreter.errors, [])
            XCTAssertEqual(interpreter.console.split(separator: "\n"), ["declined"])
        }
        let interpreter = try await run(source, network: allowed)
        XCTAssertEqual(interpreter.console.split(separator: "\n"), ["Private result"])
    }

    func testToolRequestSizeAndCancellationDiscardLateResults() async throws {
        var count = 0
        let session = KilnNetworkSession(approve: { _ in false })
        session.onTool = { _ in
            count += 1
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            return "obsolete"
        }
        for rejected in [KilnNetworkSession.ToolCall.lookup(provider: "news", query: ""),
                         .ask(instruction: "   ", context: ""),
                         .ask(instruction: "Read", context: String(repeating: "x", count: 12_289))] {
            do {
                _ = try await session.perform(rejected)
                XCTFail("Invalid input")
            } catch KilnNetworkSession.ToolIssue.invalid {}
        }
        XCTAssertEqual(count, 0)
        let job = Task { try await session.perform(.ask(instruction: "Draft", context: "")) }
        for _ in 0..<200 where count == 0 { await Task.yield() }
        XCTAssertEqual(count, 1)
        do {
            _ = try await session.perform(.ask(instruction: "Duplicate", context: ""))
            XCTFail("Concurrent request")
        } catch KilnNetworkSession.ToolIssue.busy {}
        session.cancel()
        do {
            _ = try await job.value
            XCTFail("Cancelled result")
        } catch is CancellationError {}
        XCTAssertNil(session.onTool)
    }

    func testDragGestureCallbacksSeeTranslationsAndPositions() async throws {
        let session = KilnNetworkSession(approve: { _ in false })
        let interpreter = try await run("""
        print("ready")
        """, network: session, setup: """
        let drag = DragGesture(minimumDistance: 3)
            .onChanged { value in
                print(Int(value.location.x))
            }
            .onEnded { value in
                print(Int(value.translation.height))
                print(Int(value.predictedEndTranslation.width))
            }
        """)
        XCTAssertEqual(interpreter.errors, [])
        guard case .native(.object("Gesture", let ref))? = interpreter.globalEnv.vars["drag"]?.value,
              let object = ref.value as? KGestureValue else { return XCTFail("Expected a drag gesture") }
        XCTAssertEqual(object.gesture.distance, 3)
        let position = KGesture.drag(location: .init(x: 41, y: 5), start: .init(x: 2, y: 36),
                                     translation: .init(width: 39, height: -31),
                                     end: .init(x: 58, y: 3), prediction: .init(width: 56, height: -33), time: .now)
        interpreter.perform(object.gesture.changed, [position])
        interpreter.perform(object.gesture.ended, [position])
        XCTAssertEqual(interpreter.errors, [])
        XCTAssertEqual(interpreter.console.split(separator: "\n"), ["ready", "41", "-31", "56"])
    }

    func testSuspendsWithoutReplayingPriorActionsOrBlockingMainActor() async throws {
        var calls = 0
        var ticks = 0
        let network = KilnNetworkSession(approve: { _ in true }) { request in
            calls += 1
            let pulse = Task { @MainActor in ticks += 1 }
            await pulse.value
            return (Data("answer".utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                         httpVersion: nil, headerFields: nil)!)
        }
        let engine = try await run("""
        print("before")
        do {
            let text = try await loadText()
            print(text)
        } catch {
            print("error")
        }
        print("after")
        """, network: network, setup: """
        func loadText() async throws -> String {
            print("inside")
            let url = URL(string: "https://example.org/data")!
            let (data, _) = try await URLSession.shared.data(from: url)
            return String(data: data, encoding: .utf8) ?? "none"
        }
        """)
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(engine.console.split(separator: "\n"), ["before", "inside", "answer", "after"])
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(ticks, 1)
    }

    func testDeniedRequestDoesNotReachTransportAndTryOptionalStillWorks() async throws {
        var approvals = 0
        let network = KilnNetworkSession(approve: { _ in approvals += 1; return false }) { _ in
            XCTFail("A denied request must never be sent")
            throw URLError(.cancelled)
        }
        let engine = try await run("""
        let url = URL(string: "https://example.org/data")!
        do {
            let _ = try await URLSession.shared.data(from: url)
            print("unexpected")
        } catch {
            print("denied")
        }
        if let _ = try? await URLSession.shared.data(from: url) {
            print("unexpected")
        }
        print("end")
        """, network: network)
        XCTAssertTrue(engine.errors.isEmpty, "\(engine.errors)")
        XCTAssertEqual(engine.console.split(separator: "\n"), ["denied", "end"])
        XCTAssertEqual(approvals, 2)
    }

    func testCancellationPreventsLateWritesAndAnotherRequest() async throws {
        let started = expectation(description: "started")
        var calls = 0
        let network = KilnNetworkSession(approve: { _ in true }) { _ in
            calls += 1
            started.fulfill()
            try await Task.sleep(for: .seconds(20))
            throw URLError(.timedOut)
        }
        let job = Task {
            try await run("""
            let url = URL(string: "https://example.org/data")!
            let _ = try? await URLSession.shared.data(from: url)
            print("late")
            let _ = try? await URLSession.shared.data(from: url)
            """, network: network)
        }
        await fulfillment(of: [started], timeout: 2)
        network.cancel()
        let engine = try await job.value
        XCTAssertEqual(engine.console, "")
        XCTAssertEqual(calls, 1)
    }

    func testReviewCannotApproveInsecureURLsOrCredentials() async throws {
        let network = KilnNetworkSession(approve: { _ in XCTFail("Invalid request"); return false }) { _ in
            XCTFail("Unexpected transport")
            throw URLError(.cancelled)
        }
        for address in ["file:///tmp/test", "http://example.org", "https://user@example.org", "https://example.org:8080"] {
            do {
                _ = try await network.data(for: URLRequest(url: try XCTUnwrap(URL(string: address))))
                XCTFail("Invalid request was allowed")
            } catch {}
        }
    }

    func testNestedArgumentsAndLoopsDoNotDropOrDuplicateCalls() async throws {
        var urls: [String] = []
        let network = KilnNetworkSession(approve: { _ in true }) { request in
            urls.append(request.url!.lastPathComponent)
            await Task.yield()
            return (Data(request.url!.lastPathComponent.utf8), URLResponse())
        }
        let engine = try await run("""
        var i = 0
        while i < 2 {
            i += 1
            print("count", try await load(String(i)))
        }
        repeat {
            i -= 1
            switch i {
            case 1:
                let value = (try? await load("third")) ?? "failed"
                print(value)
            default:
                break
            }
        } while i > 0
        print("done")
        """, network: network, setup: """
        func load(_ path: String) async throws -> String {
            let url = URL(string: "https://example.org/" + path)!
            let (data, _) = try await URLSession.shared.data(from: url)
            return String(data: data, encoding: .utf8) ?? "empty"
        }
        """)
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(urls, ["1", "2", "third"])
        XCTAssertEqual(engine.console.split(separator: "\n"), ["count 1", "count 2", "third", "done"])
    }

    func testLegacyRendererNeverBlocksOrSharesResponses() async throws {
        var calls = 0
        let url = "https://example.org/response"
        let network = KilnNetworkSession(approve: nil) { request in
            calls += 1
            return (Data([42]), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                httpVersion: nil, headerFields: nil)!)
        }
        let first = SwiftRunnerState(network: network)
        let second = SwiftRunnerState(network: network)
        let miss = Value.array([.nil, .nil])
        XCTAssertEqual(first.performSyncFetch(urlString: url), miss)
        let hit = await first.performAsyncFetch(urlString: url)
        XCTAssertNotEqual(hit, miss)
        XCTAssertEqual(first.performSyncFetch(urlString: url), hit)
        XCTAssertEqual(second.performSyncFetch(urlString: url), miss)
        SwiftRunnerState.clearFetchCache()
        XCTAssertEqual(first.performSyncFetch(urlString: url), miss)
        XCTAssertEqual(calls, 1)
        let denied = KilnNetworkSession(approve: { _ in false }) { _ in
            XCTFail("A declined legacy request was sent")
            throw URLError(.cancelled)
        }
        let result = await SwiftRunnerState(network: denied).performAsyncFetch(urlString: url)
        XCTAssertEqual(result, miss)
    }

    func testPreferencesAndConsoleBelongToOneRun() async throws {
        let first = KilnNetworkSession(approve: { _ in false })
        let second = KilnNetworkSession(approve: { _ in false })
        let key = UUID().uuidString
        first.setPreference(2, forKey: key)
        XCTAssertEqual(first.preference(key) as? Int, 2)
        XCTAssertNil(second.preference(key))
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
        let sawOutput = expectation(description: "Output routed to owner")
        first.onConsole = {
            XCTAssertEqual($0.utf8.count, 65_536)
            sawOutput.fulfill()
        }
        second.onConsole = { _ in XCTFail("Unexpected output in another program") }
        first.updateConsole(String(repeating: "a", count: 65_536))
        first.updateConsole("late", append: true)
        await fulfillment(of: [sawOutput], timeout: 1)
        first.cancel()
        XCTAssertNil(first.preference(key))
        XCTAssertNil(first.onConsole)
    }

    func testCallbackCannotBypassReview() async throws {
        let attempted = expectation(description: "Callback reviewed")
        let network = KilnNetworkSession(approve: { _ in attempted.fulfill(); return false }) { _ in
            XCTFail("Callback bypassed review")
            throw URLError(.cancelled)
        }
        let engine = try await run("""
        let url = URL(string: "https://example.org/data")!
        URLSession.shared.dataTask(with: url) { data, response, error in
            print("returned")
        }.resume()
        """, network: network)
        await fulfillment(of: [attempted], timeout: 1)
        for _ in 0..<100 where engine.console.isEmpty { await Task.yield() }
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(engine.console, "returned\n")
    }

    func testSimultaneousTasksHaveSeparateArguments() async throws {
        let network = KilnNetworkSession(approve: { _ in true }) { request in
            await Task.yield()
            return (Data(request.url!.lastPathComponent.utf8), URLResponse())
        }
        let program = try KEParser.parse("""
        func load(_ name: String) async throws {
            let url = URL(string: "https://example.org/" + name)!
            let (data, _) = try await URLSession.shared.data(from: url)
            print(name, String(data: data, encoding: .utf8) ?? "missing")
        }
        """)
        let engine = try KInterpreter(program: program, network: network)
        let function = KFunction(.user(try XCTUnwrap(engine.functions["load"]?.first), engine.globalEnv, nil))
        let a = Task { @MainActor in await engine.performAsync(function, [.string("a")]) }
        let b = Task { @MainActor in await engine.performAsync(function, [.string("b")]) }
        await a.value
        await b.value
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(engine.console.split(separator: "\n").sorted(), ["a a", "b b"])
    }

    func testRequestLimitsBeforeAndAfterReview() async throws {
        var approved = 0
        let network = KilnNetworkSession(approve: { _ in approved += 1; return true }) { _ in
            (Data(count: KilnNetworkSession.maxResponse + 1), URLResponse())
        }
        let url = try XCTUnwrap(URL(string: "https://example.org/test"))
        for field in ["Cookie", "Host", "Authorization", "X-Api-Key"] {
            var request = URLRequest(url: url)
            request.setValue("example", forHTTPHeaderField: field)
            do { _ = try await network.data(for: request); XCTFail("Unexpected header") }
            catch let error as URLError { XCTAssertEqual(error.code, .unsupportedURL) }
        }
        do { _ = try await network.data(for: URLRequest(url: url)); XCTFail("Oversized response") }
        catch let error as URLError { XCTAssertEqual(error.code, .dataLengthExceedsMaximum) }
        XCTAssertEqual(approved, 1)
    }

    func testCancelStopsDelayedChangesAndTimers() async throws {
        let network = KilnNetworkSession(approve: { _ in false })
        let engine = try await run("""
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { print("late") }
        """, network: network)
        let timer = Timer(timeInterval: 10, repeats: true) { _ in }
        network.keep(timer)
        network.cancel()
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(network.launch { XCTFail("A stopped view ran an action") })
        await Task.yield()
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(engine.console, "")
    }

    func testSleepAndCancellationKeepTaskOrder() async throws {
        let network = KilnNetworkSession(approve: { _ in false })
        let clock = ContinuousClock()
        let start = clock.now
        let engine = try await run("""
        print("start")
        try await Task.sleep(for: .milliseconds(25))
        print("end")
        """, network: network)
        XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), .milliseconds(20))
        XCTAssertEqual(engine.errors, [])
        XCTAssertEqual(engine.console, "start\nend\n")
        let cancelled = Task { @MainActor in
            try await run("""
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            print("late")
            """, network: network)
        }
        await Task.yield()
        cancelled.cancel()
        let result = try await cancelled.value
        XCTAssertEqual(result.console, "")
    }
}
