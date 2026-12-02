import XCTest
@testable import OneloSwift

/// #1385 — Plan Limits (`limits`: name → whole number) ride on every features
/// snapshot: the `/resolve` answer and the Event Stream's `connected` /
/// `features_updated` frames. They follow the features: same identity guards,
/// same persisted entry, cleared on an identity change.
@MainActor
final class FeaturesPlanLimitsTests: XCTestCase {

    // MARK: - Transport stub

    struct Reply {
        var status: Int = 200
        var json: [String: Any] = ["features": [String: Any]()]
        /// When set, the answer is held until the test signals it.
        var hold: DispatchSemaphore? = nil
    }

    final class Stub: URLProtocol {
        nonisolated(unsafe) static var resolveCount = 0
        nonisolated(unsafe) static var responder: (String, String?) -> Reply = { _, _ in Reply() }
        nonisolated(unsafe) static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "planlimits.invalid"
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        private var pending: Reply?

        override func startLoading() {
            let path = request.url?.path ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization")
            Self.lock.lock()
            if path.hasSuffix("/features/resolve") { Self.resolveCount += 1 }
            let reply = Self.responder(path, auth)
            Self.lock.unlock()
            pending = reply
            guard let hold = reply.hold else { return finish() }
            let thread = Thread.current
            DispatchQueue.global().async { [self] in
                hold.wait()
                perform(#selector(finish), on: thread, with: nil, waitUntilDone: false,
                        modes: [RunLoop.Mode.default.rawValue])
            }
        }

        @objc private func finish() {
            guard let reply = pending else { return }
            pending = nil
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if reply.status != 204 {
                client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: reply.json)) ?? Data())
            }
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    static let refused = Reply(status: 401, json: ["detail": ["error": "invalid_user_token"]])
    /// A `/resolve` that applies nothing, so only the stream frames shape the snapshot.
    static let noResolve = Reply(status: 500, json: [:])

    override class func setUp() {
        super.setUp()
        URLProtocol.registerClass(Stub.self)
    }
    override class func tearDown() {
        URLProtocol.unregisterClass(Stub.self)
        super.tearDown()
    }

    private var pk = ""
    private var holds: [DispatchSemaphore] = []
    /// The token source holds its `Tokens` weakly: keep them for the test.
    private var tokens: [Tokens] = []

    override func setUp() {
        super.setUp()
        pk = "onelo_pk_live_limits\(UUID().uuidString.prefix(8))"
        Stub.lock.lock()
        Stub.resolveCount = 0
        Stub.responder = { _, _ in Reply() }
        Stub.lock.unlock()
    }

    override func tearDown() {
        for h in holds { h.signal(); h.signal() }
        holds = []
        tokens = []
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("io.onelo.features.\(pk).") {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    final class Tokens {
        var current: String?
        var refreshed: String?
        init(current: String?, refreshed: String? = nil) {
            self.current = current
            self.refreshed = refreshed
        }
        @MainActor lazy var source = _OneloUserToken(
            current: { [weak self] in self?.current },
            refresh: { [weak self] in self?.refreshed }
        )
    }

    private final class Opens {
        var queries: [[String: String]] = []
        var scripts: [AsyncThrowingStream<_OneloHTTPClient.SSEEvent, Error>] = []
    }

    private func client() -> _OneloHTTPClient {
        _OneloHTTPClient(publishableKey: pk, baseURL: URL(string: "https://planlimits.invalid")!,
                         securityContext: _OneloSecurityContext())
    }

    /// Features on an injected stream that is never started.
    private func makeFeatures(_ tokens: Tokens?) -> OneloFeatures {
        if let tokens { self.tokens.append(tokens) }
        let c = client()
        return OneloFeatures(client: c, eventStream: OneloEventStream(httpClient: c), userToken: tokens?.source)
    }

    /// A standalone `OneloFeatures` owns its stream, so `_load` opens it.
    private func makeStandalone(_ tokens: Tokens, _ opens: Opens) -> OneloFeatures {
        self.tokens.append(tokens)
        let features = OneloFeatures(client: client(), userToken: tokens.source)
        features._setOpenStreamForTesting { items, _ in
            var q: [String: String] = [:]
            for i in items { q[i.name] = i.value ?? "" }
            opens.queries.append(q)
            return opens.scripts.isEmpty ? AsyncThrowingStream { _ in } : opens.scripts.removeFirst()
        }
        return features
    }

    /// A stream that delivers `frames` (type, JSON) and closes cleanly.
    private static func frames(_ frames: [(String, String)]) -> AsyncThrowingStream<_OneloHTTPClient.SSEEvent, Error> {
        AsyncThrowingStream { c in
            for (type, data) in frames { c.yield(.init(type: type, data: data)) }
            c.finish()
        }
    }

    private func respond(_ responder: @escaping (String, String?) -> Reply) {
        Stub.lock.lock(); Stub.responder = responder; Stub.lock.unlock()
    }

    private func hold() -> DispatchSemaphore {
        let s = DispatchSemaphore(value: 0)
        holds.append(s)
        return s
    }

    private static func snapshot(_ enabled: [String], limits: [String: Any]? = nil) -> [String: Any] {
        var features: [String: Any] = [:]
        for name in enabled { features[name] = ["status": "enabled"] }
        var json: [String: Any] = ["features": features]
        if let limits { json["limits"] = limits }
        return json
    }

    private func persist(_ userId: String?, enabled: [String], limits: [String: Any]? = nil) {
        var json = Self.snapshot(enabled, limits: limits)
        json["config_version"] = 3
        UserDefaults.standard.set(try! JSONSerialization.data(withJSONObject: json),
                                  forKey: "io.onelo.features.\(pk).\(userId ?? "anon")")
    }

    private func persistedLimits(_ userId: String?) -> [String: Int]? {
        guard let data = UserDefaults.standard.data(forKey: "io.onelo.features.\(pk).\(userId ?? "anon")"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["limits"] as? [String: Int]
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    /// Runs one scripted stream for `u1` to its clean close: once the stream
    /// reconnects, every frame of the first one has been dispatched.
    private func runStream(_ frames: [(String, String)]) async -> OneloFeatures {
        respond { _, _ in Self.noResolve }
        let opens = Opens()
        opens.scripts = [Self.frames(frames)]
        let features = makeStandalone(Tokens(current: "tok-u1"), opens)
        await features._load(userId: "u1")
        await features._identityResolveTask?.value
        await waitUntil { opens.queries.count >= 2 }
        features._stopPolling()
        return features
    }

    // MARK: - /resolve

    func test_resolveWithLimits_exposesThem_andPersistsThemWithTheFeatures() async {
        respond { _, _ in Reply(json: Self.snapshot(["basic"], limits: ["projects": 50])) }
        let features = makeFeatures(Tokens(current: "tok-u1"))

        await features._load(userId: "u1")
        await features._identityResolveTask?.value

        XCTAssertEqual(features.limit("projects"), 50)
        XCTAssertEqual(features.limits, ["projects": 50])
        XCTAssertNil(features.limit("seats"))
        XCTAssertEqual(features.feature("basic").status, .enabled)
        XCTAssertEqual(persistedLimits("u1"), ["projects": 50])
    }

    // MARK: - Event Stream

    func test_connectedFrame_setsTheLimits() async {
        let features = await runStream([
            ("connected", #"{"config_version":9,"features":{"basic":{"status":"enabled"}},"limits":{"projects":50}}"#),
        ])
        XCTAssertEqual(features.limit("projects"), 50)
    }

    func test_featuresUpdated_replacesTheWholeMap() async {
        let features = await runStream([
            ("connected", #"{"config_version":9,"features":{},"limits":{"projects":50,"old":1}}"#),
            ("features_updated", #"{"config_version":10,"features":{},"limits":{"projects":100,"seats":3}}"#),
        ])
        XCTAssertEqual(features.limits, ["projects": 100, "seats": 3])
    }

    func test_emptyLimitsObject_clearsTheMap() async {
        let features = await runStream([
            ("connected", #"{"config_version":9,"features":{},"limits":{"projects":50}}"#),
            ("features_updated", #"{"config_version":10,"features":{"x":{"status":"enabled"}},"limits":{}}"#),
        ])
        XCTAssertEqual(features.feature("x").status, .enabled)
        XCTAssertTrue(features.limits.isEmpty)
        XCTAssertNil(features.limit("projects"))
    }

    func test_missingOrNonObjectLimits_keepTheLastMap_andStillApplyTheFeatures() async {
        let features = await runStream([
            ("connected", #"{"config_version":9,"features":{},"limits":{"projects":50}}"#),
            ("features_updated", #"{"config_version":10,"features":{"f1":{"status":"enabled"}}}"#),
            ("features_updated", #"{"config_version":11,"features":{"f2":{"status":"enabled"}},"limits":null}"#),
            ("features_updated", #"{"config_version":12,"features":{"f3":{"status":"enabled"}},"limits":[1]}"#),
            ("features_updated", #"{"config_version":13,"features":{"f4":{"status":"enabled"}},"limits":5}"#),
            ("features_updated", #"{"config_version":14,"features":{"f5":{"status":"enabled"}},"limits":"7"}"#),
        ])
        XCTAssertEqual(features.feature("f5").status, .enabled, "the last frame's features were not applied")
        XCTAssertEqual(features.feature("f4").status, .hidden)
        XCTAssertEqual(features.limits, ["projects": 50])
    }

    func test_onlyWholeNumbersAreKept() async {
        let features = await runStream([
            ("connected", #"{"config_version":9,"features":{},"limits":{"a":1,"b":true,"c":1.5,"d":"7","e":null}}"#),
        ])
        XCTAssertEqual(features.limits, ["a": 1])
    }

    func test_upToDate_doesNotChangeTheLimits() async {
        let features = await runStream([
            ("connected", #"{"config_version":9,"features":{},"limits":{"projects":50}}"#),
            ("up_to_date", #"{"config_version":9,"limits":{"projects":1}}"#),
        ])
        XCTAssertEqual(features.limits, ["projects": 50])
    }

    func test_limitsChange_notifiesSubscribers() async {
        let features = makeFeatures(nil)
        features._applyResolveResult(["basic": ["status": "enabled"]])
        var calls = 0
        features.subscribe { calls += 1 }

        features._applyResolveResult(["basic": ["status": "enabled"]], limits: ["projects": 50])

        XCTAssertEqual(calls, 1)
        XCTAssertEqual(features.limit("projects"), 50)
    }

    // MARK: - Identity guards

    func test_anonymousFallbackStream_doesNotReplaceTheSignedInUsersLimits() async {
        persist("u1", enabled: ["basic"], limits: ["projects": 50])
        let tokens = Tokens(current: "expired", refreshed: nil)
        let opens = Opens()
        let refusal = AsyncThrowingStream<_OneloHTTPClient.SSEEvent, Error> {
            $0.finish(throwing: _OneloSSERejected(status: 401, errorCode: "invalid_user_token"))
        }
        let anonymousSnapshot = AsyncThrowingStream<_OneloHTTPClient.SSEEvent, Error> {
            $0.yield(.init(type: "connected",
                           data: #"{"config_version":4,"features":{},"limits":{"projects":1}}"#))
        }
        opens.scripts = [refusal, anonymousSnapshot]
        respond { path, auth in
            guard path.hasSuffix("/features/resolve") else { return Reply(status: 204) }
            return auth == nil ? Reply(json: Self.snapshot([], limits: ["projects": 1])) : Self.refused
        }
        let features = makeStandalone(tokens, opens)

        await features._load(userId: "u1")
        await waitUntil { opens.queries.count >= 2 }
        try? await Task.sleep(nanoseconds: 200_000_000)
        features._stopPolling()

        XCTAssertNil(opens.queries.dropFirst().first?["userId"], "the fallback connection is anonymous")
        XCTAssertEqual(features.limit("projects"), 50, "the anonymous stream's limits replaced the signed-in user's")
        XCTAssertEqual(persistedLimits("u1"), ["projects": 50])
    }

    func test_resolveForThePreviousUser_doesNotReplaceTheLimitsAfterAUserSwitch() async {
        persist("b", enabled: ["b-only"], limits: ["projects": 2])
        let tokens = Tokens(current: "tok-a")
        let features = makeFeatures(tokens)
        respond { _, _ in Reply(json: Self.snapshot(["a-only"], limits: ["projects": 1])) }
        await features._load(userId: "a")
        await features._identityResolveTask?.value
        XCTAssertEqual(features.limit("projects"), 1)

        let aAnswer = hold()
        respond { path, auth in
            guard path.hasSuffix("/features/resolve") else { return Reply(status: 204) }
            return auth == "Bearer tok-a"
                ? Reply(json: Self.snapshot(["a-only"], limits: ["projects": 1]), hold: aAnswer)
                : Reply(json: Self.snapshot(["b-only"], limits: ["projects": 2]))
        }
        Stub.lock.lock(); let before = Stub.resolveCount; Stub.lock.unlock()
        let forA = Task { await features.refresh(force: true) }
        await waitUntil { Stub.lock.lock(); defer { Stub.lock.unlock() }; return Stub.resolveCount > before }

        tokens.current = "tok-b"
        await features._load(userId: "b")
        await features._identityResolveTask?.value
        aAnswer.signal()
        await forA.value

        XCTAssertEqual(features.limits, ["projects": 2], "user a's limits were applied to user b")
        XCTAssertEqual(persistedLimits("b"), ["projects": 2], "user a's limits were persisted under user b's key")
    }

    // MARK: - Identity change

    func test_signOut_clearsTheLimits() async {
        respond { _, auth in
            auth == nil ? Reply(json: Self.snapshot([])) : Reply(json: Self.snapshot([], limits: ["projects": 50]))
        }
        let features = makeFeatures(Tokens(current: "tok-u1"))
        await features._load(userId: "u1")
        await features._identityResolveTask?.value
        XCTAssertEqual(features.limit("projects"), 50)

        await features._load(userId: nil)
        await features._identityResolveTask?.value

        XCTAssertTrue(features.limits.isEmpty, "the signed-out identity still sees u1's limits")
    }

    func test_switchToAUserWithoutAPersistedSnapshot_clearsTheLimits() async {
        let tokens = Tokens(current: "tok-u1")
        respond { _, auth in
            auth == "Bearer tok-u1"
                ? Reply(json: Self.snapshot([], limits: ["projects": 50]))
                : Reply(json: Self.snapshot(["u2-only"]))
        }
        let features = makeFeatures(tokens)
        await features._load(userId: "u1")
        await features._identityResolveTask?.value
        XCTAssertEqual(features.limit("projects"), 50)

        tokens.current = "tok-u2"
        await features._load(userId: "u2")
        await features._identityResolveTask?.value

        XCTAssertEqual(features.feature("u2-only").status, .enabled)
        XCTAssertTrue(features.limits.isEmpty, "u2 inherited u1's limits")
    }

    // MARK: - Persisted snapshot

    func test_persistedLimits_areRestoredBeforeTheNetworkAnswers() async {
        persist("u1", enabled: ["basic"], limits: ["projects": 50])
        let answer = hold()
        respond { path, _ in path.hasSuffix("/features/resolve") ? Reply(json: Self.snapshot(["basic"]), hold: answer) : Reply(status: 204) }
        let features = makeFeatures(Tokens(current: "tok-u1"))

        await features._load(userId: "u1")

        XCTAssertEqual(features.limit("projects"), 50)
        XCTAssertEqual(features.feature("basic").status, .enabled)
    }

    func test_seedPersistedSnapshot_restoresTheLimits() {
        persist("u1", enabled: ["basic"], limits: ["projects": 50])
        let features = makeFeatures(Tokens(current: nil))

        features._seedPersistedSnapshot(userId: "u1")

        XCTAssertEqual(features.limit("projects"), 50)
    }

    func test_persistedEntryWithoutLimits_givesAnEmptyMap_andLoadsTheFeatures() async {
        // Seeded from a user whose entry has limits, then an older entry without.
        persist("u1", enabled: ["basic"], limits: ["projects": 50])
        persist("u2", enabled: ["legacy"])
        let answer = hold()
        respond { path, _ in path.hasSuffix("/features/resolve") ? Reply(json: Self.snapshot([]), hold: answer) : Reply(status: 204) }
        let features = makeFeatures(Tokens(current: "tok-u1"))
        features._seedPersistedSnapshot(userId: "u1")
        XCTAssertEqual(features.limit("projects"), 50)

        await features._load(userId: "u2")

        XCTAssertEqual(features.feature("legacy").status, .enabled)
        XCTAssertTrue(features.limits.isEmpty)
    }
}
