import XCTest
@testable import OneloSwift

/// #733: a token refresh republishes the session of the SAME user. That must
/// not restart the shared Event Stream (stop + start at since_version 0 forced
/// a reconnect and a full snapshot on every refresh). Identity changes still
/// (re)start it, and the presence heartbeat must carry the refreshed token.
@MainActor
final class EventStreamTokenRefreshTests: XCTestCase {

    private final class Opens {
        var calls: [(query: [String: String], authorization: String?)] = []
        /// Finishing a continuation closes that connection cleanly (→ reconnect).
        var continuations: [AsyncThrowingStream<_OneloHTTPClient.SSEEvent, Error>.Continuation] = []
    }

    private func makeAuth(urlSession: URLSession = .shared) -> OneloAuth {
        OneloAuth(config: OneloConfig(publishableKey: "pk_live_x", apiUrl: URL(string: "https://tokenrefresh.invalid")!),
                  urlSession: urlSession, skipInitialize: true, storage: InMemorySessionStorage())
    }

    /// Every connection stays open (after one event) until the test finishes it.
    /// A connection carrying a token in `refusing` is refused as `invalid_user_token`.
    private func record(_ stream: OneloEventStream, into opens: Opens, refusing: Set<String> = []) {
        stream._openStream = { items, headers in
            var q: [String: String] = [:]
            for i in items { q[i.name] = i.value ?? "" }
            opens.calls.append((q, headers["Authorization"]))
            if let auth = headers["Authorization"], refusing.contains(auth) {
                return AsyncThrowingStream { $0.finish(throwing: _OneloSSERejected(status: 401, errorCode: "invalid_user_token")) }
            }
            return AsyncThrowingStream { c in
                c.yield(.init(type: "up_to_date", data: "{}"))
                opens.continuations.append(c)
            }
        }
    }

    private func session(_ user: String, token: String) -> OneloSession {
        OneloSession(accessToken: token, refreshToken: "r", expiresAt: Date().addingTimeInterval(900),
                     user: OneloUser(id: user, email: nil, role: .member, tenantId: nil))
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    func test_refreshForTheSameUser_keepsTheStreamConnection() async {
        let auth = makeAuth()
        let opens = Opens()
        record(auth.eventStream, into: opens)
        defer { auth._clearSessionForTesting() }

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { opens.calls.count >= 1 }
        auth.eventStream.updateSinceVersion(7)
        let starts = auth.eventStream._startCallCountForTesting
        let stops = auth.eventStream._stopCallCountForTesting

        auth._injectSessionForTesting(session("u1", token: "a2"))
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(auth.eventStream._startCallCountForTesting, starts, "a refresh must not restart the stream")
        XCTAssertEqual(auth.eventStream._stopCallCountForTesting, stops, "a refresh must not stop the stream")
        XCTAssertEqual(opens.calls.count, 1, "no new connection (and no since_version=0 snapshot) on refresh")
        XCTAssertTrue(auth.eventStream._isStartedForTesting)
    }

    func test_afterRefresh_aCleanCloseReconnectsWithTheConfirmedVersionAndTheNewToken() async {
        let auth = makeAuth()
        let opens = Opens()
        record(auth.eventStream, into: opens)
        defer { auth._clearSessionForTesting() }

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { opens.calls.count >= 1 && !opens.continuations.isEmpty }
        auth.eventStream.updateSinceVersion(7)
        auth._injectSessionForTesting(session("u1", token: "a2"))

        opens.continuations.last?.finish()
        await waitUntil { opens.calls.count >= 2 }

        XCTAssertEqual(opens.calls.count, 2)
        XCTAssertEqual(opens.calls.first?.authorization, "Bearer a1")
        XCTAssertEqual(opens.calls.last?.query["since_version"], "7")
        XCTAssertEqual(opens.calls.last?.authorization, "Bearer a2")
        XCTAssertEqual(opens.calls.last?.query["userId"], "u1")
    }

    /// A refused token left the channel anonymous (no user, no `session.revoked`,
    /// Features ignore its frames). A refresh of the same user brings it back to
    /// the user — at the confirmed version, not since_version 0.
    func test_refresh_bringsAnAnonymousFallbackBackToTheUser_atTheConfirmedVersion() async {
        let auth = makeAuth()
        let opens = Opens()
        record(auth.eventStream, into: opens, refusing: ["Bearer a1"])
        defer { auth._clearSessionForTesting() }

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { opens.calls.contains { $0.authorization == nil } }
        XCTAssertNil(auth.eventStream.connectionUserId, "precondition: the channel fell back to anonymous")
        auth.eventStream.updateSinceVersion(7)
        let anonymousCount = opens.calls.count

        auth._injectSessionForTesting(session("u1", token: "a2"))
        await waitUntil { opens.calls.count > anonymousCount }

        XCTAssertEqual(opens.calls.count, anonymousCount + 1)
        XCTAssertEqual(opens.calls.last?.authorization, "Bearer a2")
        XCTAssertEqual(opens.calls.last?.query["userId"], "u1")
        XCTAssertEqual(opens.calls.last?.query["since_version"], "7")
        XCTAssertEqual(auth.eventStream.connectionUserId, "u1")
    }

    /// A channel that delivers nothing (not even the 30 s keepalive) is dead —
    /// Mac sleep, App Nap. The shared stream has no other driver, so a refresh
    /// of the same user reopens it, keeping the confirmed version.
    func test_refresh_reopensASilentChannel_atTheConfirmedVersion() async {
        let auth = makeAuth()
        auth._streamSilenceThreshold = 0.1
        let opens = Opens()
        record(auth.eventStream, into: opens)
        defer { auth._clearSessionForTesting() }

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { opens.calls.count >= 1 }
        auth.eventStream.updateSinceVersion(7)
        let starts = auth.eventStream._startCallCountForTesting
        try? await Task.sleep(nanoseconds: 300_000_000)

        auth._injectSessionForTesting(session("u1", token: "a2"))
        await waitUntil { opens.calls.count >= 2 }

        XCTAssertEqual(opens.calls.count, 2)
        XCTAssertEqual(opens.calls.last?.query["since_version"], "7", "never back to a full snapshot")
        XCTAssertEqual(opens.calls.last?.authorization, "Bearer a2")
        XCTAssertEqual(opens.calls.last?.query["userId"], "u1")
        XCTAssertEqual(auth.eventStream._startCallCountForTesting, starts, "a reconnect, not a restart from 0")
        XCTAssertTrue(auth.eventStream._isStartedForTesting)
    }

    func test_identityChange_startsTheStreamForTheNewUser() async {
        let auth = makeAuth()
        let opens = Opens()
        record(auth.eventStream, into: opens)
        defer { auth._clearSessionForTesting() }

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { opens.calls.count >= 1 }
        auth._injectSessionForTesting(session("u2", token: "b1"))
        await waitUntil { opens.calls.count >= 2 }

        XCTAssertEqual(opens.calls.first?.query["userId"], "u1")
        XCTAssertEqual(opens.calls.last?.query["userId"], "u2")
        XCTAssertEqual(opens.calls.last?.authorization, "Bearer b1")
    }

    func test_sessionCleared_stopsTheStream() async {
        let auth = makeAuth()
        let opens = Opens()
        record(auth.eventStream, into: opens)

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { opens.calls.count >= 1 }
        XCTAssertTrue(auth.eventStream._isStartedForTesting)
        auth._clearSessionForTesting()

        XCTAssertFalse(auth.eventStream._isStartedForTesting)
    }

    func test_refresh_heartbeatSendsTheNewToken() async {
        let recorder = RequestRecorder()
        let auth = makeAuth(urlSession: URLSession(configuration: recorder.sessionConfig()))
        record(auth.eventStream, into: Opens())
        defer { auth._clearSessionForTesting() }
        func heartbeats() -> [String?] {
            zip(recorder.recordedURLs, recorder.recordedHeaders)
                .filter { $0.0.path.hasSuffix("/api/sdk/presence/heartbeat") }
                .map { $0.1["Authorization"] }
        }

        auth._injectSessionForTesting(session("u1", token: "a1"))
        await waitUntil { heartbeats().count >= 1 }
        auth._injectSessionForTesting(session("u1", token: "a2"))
        await waitUntil { heartbeats().count >= 2 }

        XCTAssertEqual(heartbeats().first, "Bearer a1")
        XCTAssertEqual(heartbeats().last, "Bearer a2", "after a refresh the heartbeat must not send the old token")
    }
}
