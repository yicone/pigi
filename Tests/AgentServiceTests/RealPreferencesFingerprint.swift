import CryptoKit
import Foundation

/// Strict, read-only fingerprint of a preference domain's translation keys.
/// Compiled into both the XCTest target and the window regression harness; it
/// must stay free of XCTest and PigiCore dependencies (Foundation+CryptoKit).
/// Every read failure throws — there is no "cannot read" fallback state.
struct RealPreferencesFingerprint: Equatable, Sendable {
    enum Failure: Error, Equatable {
        case spawnFailed
        case exited(Int32)
        case emptyOutput
        case malformedPlist
        case notDictionary
    }

    struct Entry: Equatable, Sendable {
        enum State: String, Equatable, Sendable { case absent, present }
        enum Kind: String, Equatable, Sendable { case data, string, integer, real, bool, date, array, dict, other }
        let key: String
        let state: State
        let kind: Kind
        let length: Int
        let sha256: String
    }

    static let watchedKeys = ["translation.config", "translation.privacy.v1"]
    let entries: [Entry]

    /// `defaults export` on a never-created domain exits 0 with an empty dict
    /// (verified on this platform), so any nonzero exit is a real failure.
    static func read(domain: String = "one.yic.pigi",
                     defaultsExecutable: URL = URL(fileURLWithPath: "/usr/bin/defaults"),
                     timeout: TimeInterval = 30) throws -> RealPreferencesFingerprint {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = defaultsExecutable
        process.arguments = ["export", domain, "-"]
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw Failure.spawnFailed
        }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw Failure.exited(process.terminationStatus)
        }
        return try parse(exported: output)
    }

    static func parse(exported: Data) throws -> RealPreferencesFingerprint {
        guard !exported.isEmpty else { throw Failure.emptyOutput }
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: exported, options: [], format: nil)
        } catch {
            throw Failure.malformedPlist
        }
        guard let domain = object as? [String: Any] else { throw Failure.notDictionary }
        return RealPreferencesFingerprint(entries: watchedKeys.map { entry(for: $0, in: domain) })
    }

    private static func entry(for key: String, in domain: [String: Any]) -> Entry {
        guard let value = domain[key] else {
            return Entry(key: key, state: .absent, kind: .other, length: 0, sha256: "-")
        }
        let kind: Entry.Kind
        let length: Int
        let payload: Data
        switch value {
        case let data as Data:
            kind = .data; length = data.count; payload = data
        case let string as String:
            kind = .string; length = string.count; payload = plistData(of: string)
        case let number as NSNumber:
            length = 0; payload = plistData(of: number)
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                kind = .bool
            } else {
                kind = ["f", "d"].contains(String(cString: number.objCType)) ? .real : .integer
            }
        case let date as Date:
            kind = .date; length = 0; payload = plistData(of: date)
        case let array as [Any]:
            kind = .array; length = array.count; payload = plistData(of: array)
        case let dictionary as [String: Any]:
            kind = .dict; length = dictionary.count; payload = plistData(of: dictionary)
        default:
            kind = .other; length = 0; payload = Data(String(describing: type(of: value)).utf8)
        }
        return Entry(key: key, state: .present, kind: kind, length: length, sha256: sha256Hex(payload))
    }

    private static func plistData(of value: Any) -> Data {
        (try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)) ?? Data()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
