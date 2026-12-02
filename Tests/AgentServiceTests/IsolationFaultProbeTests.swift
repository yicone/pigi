import XCTest
@testable import PigiCore

/// Acceptance-evidence probes, XCTSkip'd unless PIGI_XCTEST_FAULT is one of
/// throw|assert|init-throw. Each mode writes into a disposable suite named
/// from PIGI_XCTEST_FAULT_SUITE_PREFIX and then hits a fault; the base class
/// tearDown (or the fixture's own catch) must still remove the suite. When
/// PIGI_XCTEST_FAULT_OUT is set, the shared suite name and every suite this
/// test registers are appended there so the caller can verify each by name.
final class IsolationFaultProbeTests: IsolatedPreferencesTestCase {
    private struct ProbeFault: Error {}

    override func setUp() {
        super.setUp()
        report(IsolatedPreferencesTestCase.sharedSuite)
    }

    private func report(_ suite: String) {
        guard let out = ProcessInfo.processInfo.environment["PIGI_XCTEST_FAULT_OUT"] else { return }
        let url = URL(fileURLWithPath: out)
        let line = (suite + "\n").data(using: .utf8)!
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(line); try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }

    private func probeDefaults(prefix: String) -> UserDefaults {
        let suite = makeSuiteName(prefix: prefix)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        report(suite)
        return defaults
    }

    func testFaultPathLeavesNoResidue() async throws {
        guard let mode = ProcessInfo.processInfo.environment["PIGI_XCTEST_FAULT"],
              ["throw", "assert", "init-throw"].contains(mode) else {
            throw XCTSkip("fault probe disabled: PIGI_XCTEST_FAULT unset")
        }
        let prefix = ProcessInfo.processInfo.environment["PIGI_XCTEST_FAULT_SUITE_PREFIX"]
            ?? "pigi-tests.fault-probe.\(mode)"
        switch mode {
        case "throw":
            probeDefaults(prefix: prefix).set("probe", forKey: "probe-key")
            throw ProbeFault()
        case "assert":
            probeDefaults(prefix: prefix).set("probe", forKey: "probe-key")
            XCTFail("injected assertion failure")
        default:
            report("\(prefix).init-throw")
            _ = try await ProductionFixture(suite: "\(prefix).init-throw", failingSeeding: true)
        }
    }
}
