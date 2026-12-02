import Foundation

/// Session storage held in process memory, for non-interactive test runs (#1221).
///
/// Visible only to `@_spi(Testing) import OneloSwift`. Apps never see it: the
/// public `OneloAuth(config:)` and `Onelo(publishableKey:…)` keep storing the
/// session in the Keychain (`OneloSessionStorageFactory.production()`).
///
/// A test binary such as the sdk-e2e runner is ad-hoc signed and rebuilt with a
/// new code identity each time, so every Keychain access raises a "… wants to
/// access key com.onelo.auth.…" dialog and the run stalls. Building the SDK over
/// this store keeps the session in memory and never touches the Keychain. It is
/// SPI rather than `#if DEBUG` / `@testable` because the runner is built
/// `-c release`.
@_spi(Testing)
public final class OneloInMemorySessionStorage: OneloSessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public func set(_ value: String, forKey key: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }

    public func get(forKey key: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    public func delete(forKey key: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[key] = nil
    }

    public func clear() throws {
        lock.lock(); defer { lock.unlock() }
        values.removeAll()
    }

    /// Nothing to do: this store never migrated a legacy Keychain session.
    public func sessionRefreshSucceeded(refreshToken: String) {}
}
