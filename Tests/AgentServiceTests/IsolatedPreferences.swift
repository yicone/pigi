import CryptoKit
import XCTest
@testable import PigiCore

/// Read-only fingerprint of the real application preference domain: SHA-256
/// over the raw bytes of the two translation keys, or "absent" when neither
/// exists. Never surfaces stored values.
enum RealPreferencesGuard {
    static func fingerprint(suiteName: String = "one.yic.pigi") -> String {
        guard let domain = UserDefaults(suiteName: suiteName) else { return "unreadable" }
        var raw = Data()
        var found = false
        for key in ["translation.config", "translation.privacy.v1"] {
            if let value = domain.data(forKey: key) {
                found = true
                raw.append(value)
            }
        }
        guard found else { return "absent" }
        return SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    }
}

/// Base class for tests that may touch translation preferences. Installs a
/// disposable CorePreferences domain once per process so the lazy
/// TranslationPrivacySettings.shared and any default-argument stores bind to a
/// pigi-tests.* suite instead of the real one.yic.pigi domain, then asserts the
/// real domain did not change across each test.
class IsolatedPreferencesTestCase: XCTestCase {
    private static let installIsolatedDefaults: Void = {
        let suite = "pigi-tests.xctest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        CorePreferences.defaults = defaults
    }()

    override class func setUp() {
        super.setUp()
        _ = installIsolatedDefaults
    }

    private var realFingerprintBefore = ""

    override func setUp() {
        super.setUp()
        realFingerprintBefore = RealPreferencesGuard.fingerprint()
    }

    override func tearDown() {
        XCTAssertEqual(RealPreferencesGuard.fingerprint(), realFingerprintBefore,
                       "real one.yic.pigi translation preferences changed")
        super.tearDown()
    }
}

final class RealPreferencesGuardTests: XCTestCase {
    func testGuardDetectsChangeOnTemporarySuite() {
        let suite = "pigi-tests.guard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.removePersistentDomain(forName: suite)
        let before = RealPreferencesGuard.fingerprint(suiteName: suite)
        defaults.set(Data([0x70, 0x69, 0x67, 0x69]), forKey: "translation.config")
        let after = RealPreferencesGuard.fingerprint(suiteName: suite)
        XCTAssertNotEqual(after, before)
        XCTAssertEqual(RealPreferencesGuard.fingerprint(suiteName: suite), after)
    }
}
