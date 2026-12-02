import XCTest
@testable import PigiCore

/// Base class for tests that may touch preference domains. Installs one
/// disposable CorePreferences suite per process so the lazy
/// TranslationPrivacySettings.shared and default-argument stores bind to a
/// pigi-tests.* suite instead of the real one.yic.pigi domain; asserts the real
/// domain did not change across each test; and removes every suite the test
/// registered through makeDefaults(prefix:).
class IsolatedPreferencesTestCase: XCTestCase {
    private static let sharedSuite = "pigi-tests.xctest.\(UUID().uuidString)"
    private static let installIsolatedDefaults: Void = {
        let defaults = UserDefaults(suiteName: sharedSuite)!
        defaults.removePersistentDomain(forName: sharedSuite)
        CorePreferences.defaults = defaults
        XCTestObservationCenter.shared.addTestObserver(
            BundleFinishObserver(suite: sharedSuite, defaults: defaults))
    }()

    override class func setUp() {
        super.setUp()
        _ = installIsolatedDefaults
    }

    private var registeredSuites: [String] = []
    private var realFingerprintBefore: RealPreferencesFingerprint?

    /// Disposable suite that tearDown removes and asserts gone.
    func makeDefaults(prefix: String) -> UserDefaults {
        let suite = makeSuiteName(prefix: prefix)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// Register a disposable suite name without materializing the UserDefaults
    /// (for call sites that must create it on a specific actor).
    func makeSuiteName(prefix: String) -> String {
        let suite = "\(prefix).\(UUID().uuidString)"
        registeredSuites.append(suite)
        return suite
    }

    override func setUp() {
        super.setUp()
        do {
            realFingerprintBefore = try RealPreferencesFingerprint.read()
        } catch {
            realFingerprintBefore = nil
            XCTFail("cannot read real one.yic.pigi translation preferences")
        }
    }

    override func tearDown() {
        for suite in registeredSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            XCTAssertNil(UserDefaults.standard.persistentDomain(forName: suite),
                         "disposable test suite was not removed")
        }
        registeredSuites = []
        // Clear the shared suite's contents so state cannot leak across tests;
        // the suite object itself stays bound to CorePreferences.
        UserDefaults(suiteName: IsolatedPreferencesTestCase.sharedSuite)?
            .removePersistentDomain(forName: IsolatedPreferencesTestCase.sharedSuite)
        do {
            let after = try RealPreferencesFingerprint.read()
            if let before = realFingerprintBefore {
                XCTAssertEqual(after, before, "real one.yic.pigi translation preferences changed")
            } else {
                XCTFail("real one.yic.pigi fingerprint was not captured before the test")
            }
        } catch {
            XCTFail("cannot read real one.yic.pigi translation preferences")
        }
        super.tearDown()
    }
}

private final class BundleFinishObserver: NSObject, XCTestObservation {
    private let suite: String
    private let defaults: UserDefaults
    init(suite: String, defaults: UserDefaults) {
        self.suite = suite
        self.defaults = defaults
    }
    func testBundleDidFinish(_ testBundle: Bundle) {
        defaults.removePersistentDomain(forName: suite)
    }
}

/// makeDefaults registration/removal itself, on a synthetic suite. The
/// tearDown assertion is part of what this exercises.
final class IsolatedPreferencesTests: IsolatedPreferencesTestCase {
    func testMakeDefaultsRegistersAndCleans() {
        let defaults = makeDefaults(prefix: "pigi-tests.make-defaults")
        defaults.set("probe", forKey: "probe-key")
        XCTAssertEqual(defaults.string(forKey: "probe-key"), "probe")
    }

    func testRemovalLeavesNoPersistentDomain() {
        let suite = "pigi-tests.manual-removal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("probe", forKey: "probe-key")
        defaults.removePersistentDomain(forName: suite)
        XCTAssertNil(UserDefaults.standard.persistentDomain(forName: suite),
                     "removePersistentDomain did not drop the suite domain")
    }
}
