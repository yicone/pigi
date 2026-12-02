import XCTest
@testable import PigiCore

/// Synthetic-only coverage for RealPreferencesFingerprint: stub `defaults`
/// binaries in a temp dir for read(), inline plists for parse(). Nothing here
/// reads or writes a real preference domain.
final class RealPreferencesFingerprintTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func stub(named name: String, body: String, executable: Bool = true) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    private func stubServing(_ name: String, domain: Any) throws -> URL {
        let served = directory.appendingPathComponent("\(name).plist")
        try PropertyListSerialization.data(fromPropertyList: domain, format: .xml, options: 0).write(to: served)
        return try stub(named: name, body: "#!/bin/sh\ncat '\(served.path)'\n")
    }

    private func fingerprint(_ domain: [String: Any]) throws -> RealPreferencesFingerprint {
        try RealPreferencesFingerprint.parse(exported: PropertyListSerialization.data(
            fromPropertyList: domain, format: .xml, options: 0))
    }

    private func readWith(_ stub: URL, domain: String = "pigi-tests.fingerprint.probe") throws -> RealPreferencesFingerprint {
        try RealPreferencesFingerprint.read(domain: domain, defaultsExecutable: stub)
    }

    func testReadFailuresThrow() throws {
        XCTAssertThrowsError(try readWith(stub(named: "exit1", body: "#!/bin/sh\nexit 1\n"))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .exited(1))
        }
        XCTAssertThrowsError(try readWith(stub(named: "garbage", body: "#!/bin/sh\nprintf 'not a plist'\n"))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .malformedPlist)
        }
        XCTAssertThrowsError(try readWith(stub(named: "empty", body: "#!/bin/sh\nexit 0\n"))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .emptyOutput)
        }
        XCTAssertThrowsError(try readWith(stubServing("array", domain: ["a", "b"]))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .notDictionary)
        }
        XCTAssertThrowsError(try readWith(stub(named: "noexec", body: "#!/bin/sh\nexit 0\n", executable: false))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .spawnFailed)
        }
    }

    func testParseFailuresThrow() throws {
        XCTAssertThrowsError(try RealPreferencesFingerprint.parse(exported: Data())) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .emptyOutput)
        }
        XCTAssertThrowsError(try RealPreferencesFingerprint.parse(exported: Data("not a plist".utf8))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .malformedPlist)
        }
        XCTAssertThrowsError(try RealPreferencesFingerprint.parse(exported: PropertyListSerialization.data(
            fromPropertyList: [1, 2, 3], format: .xml, options: 0))) {
            XCTAssertEqual($0 as? RealPreferencesFingerprint.Failure, .notDictionary)
        }
    }

    func testMovedDataIsNotEqual() throws {
        let first = try fingerprint(["translation.config": Data([1, 2, 3])])
        let second = try fingerprint(["translation.privacy.v1": Data([1, 2, 3])])
        XCTAssertNotEqual(first, second)
    }

    func testDistinguishers() throws {
        XCTAssertNotEqual(try fingerprint([:]), try fingerprint(["translation.config": 7]))
        XCTAssertNotEqual(try fingerprint([:]), try fingerprint(["translation.privacy.v1": Data()]))
        XCTAssertNotEqual(try fingerprint(["translation.config": Data("same text".utf8)]),
                          try fingerprint(["translation.config": "same text"]))
        XCTAssertNotEqual(try fingerprint(["translation.config": true]),
                          try fingerprint(["translation.config": 1]))
        XCTAssertNotEqual(try fingerprint(["translation.config": Data([0x61])]),
                          try fingerprint(["translation.config": Data([0x61, 0x61])]))
        XCTAssertNotEqual(try fingerprint(["translation.config": 1]),
                          try fingerprint(["translation.config": 1.0]))
    }

    func testIdenticalInputIsIdenticalAndAbsentShape() throws {
        let domain: [String: Any] = ["translation.config": Data([0, 1]), "translation.privacy.v1": 42]
        XCTAssertEqual(try fingerprint(domain), try fingerprint(domain))
        let absent = try fingerprint([:])
        XCTAssertEqual(absent.entries.map(\.key), RealPreferencesFingerprint.watchedKeys)
        XCTAssertTrue(absent.entries.allSatisfy { $0.state == .absent && $0.sha256 == "-" })
    }
}
