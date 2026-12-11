import Foundation
import XCTest
@testable import PigiCore

/// A separate synthetic entry. No defaults export/fingerprint, shared production preferences,
/// or persistent suites. The existing IsolatedPreferencesTestCase guards remain unchanged.
class SyntheticPreferencesTestCase: XCTestCase {
    override class func setUp() {
        super.setUp()
        CorePreferences.defaults = MemoryPreferences()
    }

    override func setUp() {
        super.setUp()
        CorePreferences.defaults = MemoryPreferences()
    }

    func makeDefaults(prefix: String) -> UserDefaults { MemoryPreferences() }
}

/// All reads and writes terminate in this dictionary; Foundation's persistent domains are unused.
final class MemoryPreferences: UserDefaults, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: "pigi-synthetic-unused.\(UUID().uuidString)")! }
    override func object(forKey key: String) -> Any? { lock.lock(); defer { lock.unlock() }; return values[key] }
    override func set(_ value: Any?, forKey key: String) { lock.lock(); defer { lock.unlock() }; values[key] = value }
    override func removeObject(forKey key: String) { set(nil, forKey: key) }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { lock.lock(); defer { lock.unlock() }; return values }
    override func persistentDomain(forName name: String) -> [String: Any]? { dictionaryRepresentation() }
    override func removePersistentDomain(forName name: String) { lock.lock(); defer { lock.unlock() }; values.removeAll() }
    override func register(defaults registrationDictionary: [String: Any]) {
        lock.lock(); defer { lock.unlock() }; values.merge(registrationDictionary) { current, _ in current }
    }
}
