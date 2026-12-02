import XCTest
@_spi(Testing) import OneloSwift

/// #1221 — the in-memory session store that a separate package (the sdk-e2e
/// runner, built `-c release`) reaches through `@_spi(Testing)`, without
/// `@testable`. This file deliberately imports the SDK with the SPI only, so it
/// fails to compile if the store or its initializers stop being SPI-visible.
@MainActor
final class InMemorySessionStorageSPITests: XCTestCase {

    /// Never answers: every request fails fast, nothing reaches a real backend.
    private let apiUrl = URL(string: "https://spi1221.example.invalid")!

    private func config() -> OneloConfig {
        OneloConfig(publishableKey: "onelo_pk_test_spi1221", apiUrl: apiUrl)
    }

    /// A complete, restorable session — the fields `hasStoredSessionSync()` requires.
    private func seedSession(_ store: OneloInMemorySessionStorage, userId: String = "u-1221") throws {
        try store.set("access-\(userId)", forKey: "access_token")
        try store.set("refresh-\(userId)", forKey: "refresh_token")
        try store.set(String(Date().addingTimeInterval(3600).timeIntervalSince1970), forKey: "expires_at")
        try store.set(#"{"id":"\#(userId)","role":"member"}"#, forKey: "user_json")
    }

    func test_store_sets_gets_deletes_and_clears_values() throws {
        let store = OneloInMemorySessionStorage()
        XCTAssertNil(try store.get(forKey: "access_token"))

        try store.set("a", forKey: "access_token")
        try store.set("r", forKey: "refresh_token")
        XCTAssertEqual(try store.get(forKey: "access_token"), "a")
        XCTAssertEqual(try store.get(forKey: "refresh_token"), "r")

        try store.set("a2", forKey: "access_token")
        XCTAssertEqual(try store.get(forKey: "access_token"), "a2")

        try store.delete(forKey: "access_token")
        XCTAssertNil(try store.get(forKey: "access_token"))
        XCTAssertEqual(try store.get(forKey: "refresh_token"), "r")

        try store.clear()
        XCTAssertNil(try store.get(forKey: "refresh_token"))
    }

    func test_auth_restores_from_and_signs_out_of_the_in_memory_store() async throws {
        let store = OneloInMemorySessionStorage()
        try seedSession(store)

        let auth = OneloAuth(config: config(), storage: store)
        XCTAssertTrue(auth.hasStoredSessionSync(), "auth must read the session from the injected store")

        try await auth.signOut()
        XCTAssertNil(try store.get(forKey: "access_token"))
        XCTAssertNil(try store.get(forKey: "refresh_token"))
        XCTAssertFalse(auth.hasStoredSessionSync())
    }

    func test_auth_sees_a_session_written_to_the_store_after_init() throws {
        let store = OneloInMemorySessionStorage()
        let auth = OneloAuth(config: config(), storage: store)
        XCTAssertFalse(auth.hasStoredSessionSync())

        try seedSession(store)
        XCTAssertTrue(auth.hasStoredSessionSync())

        try store.clear()
        XCTAssertFalse(auth.hasStoredSessionSync())
    }

    func test_onelo_builds_its_auth_over_the_in_memory_store() throws {
        let store = OneloInMemorySessionStorage()
        try seedSession(store)

        let onelo = Onelo(publishableKey: "onelo_pk_test_spi1221", baseURL: apiUrl,
                          autoLifecycleRefresh: false, storage: store)
        XCTAssertTrue(onelo.auth.authObject.hasStoredSessionSync(),
                      "Onelo must build its auth over the injected store")
    }
}
