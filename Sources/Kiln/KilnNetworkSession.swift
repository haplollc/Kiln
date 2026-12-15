import Foundation

/// A single rendered program's request lifetime. A host may provide its own
/// trusted review UI. It receives the actual request after evaluation, before
/// any network operation. Approval applies to this one request only.
@MainActor
public final class KilnNetworkSession {
    public typealias Approval = @MainActor (URLRequest) async -> Bool

    /// Session-scoped actions. A host may expose local generation or a
    /// named lookup through its own review UI. No global bridge is used.
    public enum ToolCall: Equatable, Sendable {
        case ask(instruction: String, context: String)
        case lookup(provider: String, query: String)
    }

    public typealias Tool = @MainActor (ToolCall) async throws -> String
    public var onTool: Tool?
    private var currentTool: Task<String, Error>?
    private var calls = 0
    typealias Transport = @MainActor (URLRequest) async throws -> (Data, URLResponse)
    let review: Approval?
    /// Optional live console for hosts rendering multiple programs at once.
    /// Reviewed programs do not publish into the shared runner.
    public var onConsole: (@MainActor (String) -> Void)?
    /// First uncaught interpreter error for this render. The callback runs
    /// after the current view update, and is discarded on cancellation.
    public var onRuntimeError: (@MainActor (String) -> Void)?
    private var reportedFailure = false
    private var console = ""
    private var pendingPublish = false
    private var snapshot: KilnSessionData?
    private var didChange: (@MainActor (KilnSessionData) -> Void)?
    private var refused: (@MainActor () -> Void)?
    private var memory: [String: Any] = [:]
    var isReviewed: Bool { review != nil }
    private let transport: Transport
    private let client: URLSession?
    private var jobs: [UUID: Task<(Data, URLResponse), Error>] = [:]
    private var waits: [UUID: Task<Void, Error>] = [:]
    private var actions: [UUID: Task<Void, Never>] = [:]
    private var timers: [ObjectIdentifier: Timer] = [:]
    private(set) var stopped = false
    nonisolated static let maxResponse = 8 << 20

    /// Reviewed sessions use an isolated client without shared HTTP cookies,
    /// saved credentials, redirects or a persistent response cache.
    public convenience init(approve: @escaping Approval) {
        self.init(review: approve)
    }

    /// Only hosts opting into storage can restore an isolated snapshot. Approval
    /// is required just as in the ordinary, ephemeral reviewed session.
    public convenience init(data: KilnSessionData,
                            onChange: @escaping @MainActor (KilnSessionData) -> Void,
                            onStorageLimit: @escaping @MainActor () -> Void,
                            approve: @escaping Approval) {
        self.init(review: approve)
        snapshot = data
        didChange = onChange
        refused = onStorageLimit
    }

    convenience init() { self.init(review: nil) }

    private init(review: Approval?) {
        self.review = review
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        client = session
        let restricted = review != nil
        transport = { request in
            try await Self.download(request, client: session, restricted: restricted)
        }
    }

    init(approve: Approval?, transport: @escaping Transport) {
        self.review = approve
        self.transport = transport
        self.client = nil
    }

    /// Stop the program explicitly when unmounting it. Late completions and
    /// queued actions from this session no longer have access to its views.
    public func cancel() {
        stopped = true
        currentTool?.cancel()
        currentTool = nil
        onTool = nil
        snapshot = nil
        didChange = nil
        refused = nil
        memory.removeAll()
        console = ""
        onConsole = nil
        onRuntimeError = nil
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        for wait in waits.values { wait.cancel() }
        waits.removeAll()
        for action in actions.values { action.cancel() }
        actions.removeAll()
        for timer in timers.values { timer.invalidate() }
        timers.removeAll()
        client?.invalidateAndCancel()
    }

    func reportRuntimeError(_ message: String) {
        guard !stopped, !reportedFailure, onRuntimeError != nil else { return }
        reportedFailure = true
        let text = Self.truncate(message, to: 1_024)
        Task { @MainActor [weak self] in
            guard let self, !self.stopped else { return }
            self.onRuntimeError?(text)
        }
    }

    func updateConsole(_ text: String, append: Bool = false) {
        guard !stopped else { return }
        if !isReviewed {
            if append { SwiftRunner.shared.consoleOutput += text }
            else { SwiftRunner.shared.consoleOutput = text }
            return
        }
        if append { console += Self.truncate(text, to: 65_536 - console.utf8.count) }
        else { console = Self.truncate(text, to: 65_536) }
        guard !pendingPublish else { return }
        pendingPublish = true
        Task { @MainActor [weak self] in
            guard let self, !self.stopped else { return }
            self.pendingPublish = false
            self.onConsole?(self.console)
        }
    }

    static func truncate(_ text: String, to bytes: Int) -> String {
        if bytes <= 0 { return "" }
        if text.utf8.count <= bytes { return text }
        return String(decoding: text.utf8.prefix(max(0, bytes - 3)), as: UTF8.self)
    }

    // Reviewed runs default to an ephemeral dictionary. An opting-in host
    // can persist its own snapshots, without access to native defaults.
    func preference(_ key: String) -> Any? {
        if stopped { return nil }
        if let snapshot { return snapshot.values[key]?.raw }
        return isReviewed ? memory[key] : UserDefaults.standard.object(forKey: key)
    }

    func setPreference(_ value: Any?, forKey key: String) {
        guard !stopped else { return }
        if let update = snapshot?.set(value, key: key) {
            switch update {
            case .accepted: if let snapshot { didChange?(snapshot) }
            case .refused: refused?()
            case .unchanged: break
            }
            return
        }
        guard key.utf8.count <= 1024 else { return }
        if let text = value as? String, text.utf8.count > 16_384 { return }
        if isReviewed {
            guard value == nil || memory.count < 128 || memory[key] != nil else { return }
            memory[key] = value
        } else {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    func pause(seconds: Double) async throws {
        guard !stopped, !Task.isCancelled, waits.count < 64 else { throw CancellationError() }
        let id = UUID()
        let task = Task { try await Task.sleep(for: .seconds(seconds)) }
        waits[id] = task
        defer { waits.removeValue(forKey: id) }
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: { task.cancel() }
    }

    func keep(_ timer: Timer) {
        timers = timers.filter { $0.value.isValid }
        guard !stopped, timers.count < 128 else { timer.invalidate(); return }
        timers[ObjectIdentifier(timer)] = timer
    }

    @discardableResult
    func launch(_ action: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !stopped, actions.count < 64 else { return nil }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.actions.removeValue(forKey: id) }
            guard self?.stopped == false, !Task.isCancelled else { return }
            await action()
        }
        actions[id] = task
        return task
    }

    enum ToolIssue: LocalizedError {
        case unavailable, invalid, busy, tooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: "This host hasn't enabled that action."
            case .busy: "Finish the current action first."
            case .invalid: "Use a short, nonempty instruction or search."
            case .tooLarge: "Use a shorter request or reopen this mini app."
            }
        }
    }

    func perform(_ call: ToolCall) async throws -> String {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard isReviewed, let onTool else { throw ToolIssue.unavailable }
        guard currentTool == nil else { throw ToolIssue.busy }
        guard calls < 64 else { throw ToolIssue.tooLarge }
        switch call {
        case .ask(let instruction, let context):
            guard instruction.utf8.count <= 2048, context.utf8.count <= 12_288,
                  !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolIssue.invalid }
        case .lookup(let name, let query):
            guard !name.isEmpty, name.utf8.count <= 32, query.utf8.count <= 768,
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolIssue.invalid }
        }
        calls += 1
        let job = Task { @MainActor in
            try Task.checkCancellation()
            return try await onTool(call)
        }
        currentTool = job
        defer { currentTool = nil }
        let result = try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard result.utf8.count <= 32_768 else { throw ToolIssue.tooLarge }
        return result
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard let url = request.url, let host = url.host, !host.isEmpty,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { throw URLError(.badURL) }
        if review != nil {
            let headers = request.allHTTPHeaderFields ?? [:]
            let allowedHeaders: Set<String> = ["accept", "accept-language", "content-type"]
            guard ["GET", "HEAD", "POST"].contains(request.httpMethod ?? "GET"),
                  headers.count <= allowedHeaders.count,
                  headers.allSatisfy({ allowedHeaders.contains($0.key.lowercased()) && $0.value.utf8.count <= 1024 }),
                  request.httpMethod == "POST" || request.httpBody?.isEmpty != false,
                  url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
                  request.httpBodyStream == nil, (request.httpBody?.count ?? 0) <= 64 << 10,
                  url.absoluteString.utf8.count < 8 << 10 else { throw URLError(.unsupportedURL) }
        }
        guard jobs.count < 8 else { throw URLError(.resourceUnavailable) }
        let id = UUID()
        let job = Task { @MainActor [review, transport] in
            try Task.checkCancellation()
            if let review {
                let approved = await review(request)
                try Task.checkCancellation()
                guard approved else { throw URLError(.userAuthenticationRequired) }
            }
            return try await transport(request)
        }
        jobs[id] = job
        defer { jobs.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            do {
                let result = try await job.value
                guard !stopped, !job.isCancelled else { throw CancellationError() }
                try Task.checkCancellation()
                guard result.0.count <= Self.maxResponse else { throw URLError(.dataLengthExceedsMaximum) }
                return result
            } catch {
                if stopped || job.isCancelled || Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: { job.cancel() }
    }

    private nonisolated static func download(
        _ request: URLRequest, client: URLSession, restricted: Bool
    ) async throws -> (Data, URLResponse) {
        let delegate = KilnDownloadDelegate(restricted: restricted, limit: maxResponse)
        let (file, response) = try await client.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= delegate.limit else { throw URLError(.dataLengthExceedsMaximum) }
        return (try Data(contentsOf: file, options: .mappedIfSafe), response)
    }
}

private final class KilnDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let restricted: Bool
    let limit: Int

    init(restricted: Bool, limit: Int) { self.restricted = restricted; self.limit = limit }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(restricted ? nil : request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten written: Int64,
                    totalBytesExpectedToWrite total: Int64) {
        if max(total, written) > Int64(limit) { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
