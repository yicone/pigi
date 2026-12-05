import XCTest
@testable import PigiCore

/// The list read path must hand the stored To header to the app, so the detail
/// header shows who the mail was addressed to. Synthetic in-memory data only.
final class ArchiveRecipientTests: XCTestCase {
    private let account = "me@example.invalid"

    private func makeEngine() async throws -> LocalEngine {
        let engine = LocalEngine()
        try await engine.useRecipientStore()
        return engine
    }

    private func draft(id: String, to: String, labels: [String], subject: String) -> LocalEngine.Draft {
        LocalEngine.Draft(account: account, id: id, threadID: "thread-\(id)", date: 1_000, subject: subject,
                          name: "Me", address: account, to: to, snippet: "synthetic", labels: labels,
                          attachments: [], size: 1, html: "", text: "synthetic body", headers: [:])
    }

    func testSentMailCarriesStoredRecipientThroughChangesAndSearch() async throws {
        let engine = try await makeEngine()
        let to = "Friend <friend@example.net>, other@example.org"
        try await engine.save(draft(id: "sent-1", to: to, labels: ["SENT"], subject: "Recipient fixture"))

        let changed = try await engine.changedRecipients()
        XCTAssertEqual(changed["sent-1"], .some(to))
        XCTAssertNotEqual(changed["sent-1"], .some(account))

        let short = try await engine.searchedRecipients("Re", account: account)
        XCTAssertEqual(short["sent-1"], .some(to))
        let fts = try await engine.searchedRecipients("Recipient fixture", account: account)
        XCTAssertEqual(fts["sent-1"], .some(to))
    }

    func testMissingRecipientStaysEmptyInsteadOfBecomingTheAccount() async throws {
        let engine = try await makeEngine()
        try await engine.save(draft(id: "empty-to", to: "", labels: ["SENT"], subject: "Empty"))
        try await engine.rawRun("INSERT INTO messages(account,id,date,subject,status,seq) VALUES(?,?,?,?,?,?)",
                                [.text(account), .text("null-to"), .int(1_000), .text("Null"), .text("inbox"), .int(100)])

        let changed = try await engine.changedRecipients()
        XCTAssertEqual(changed["empty-to"], .some(""))
        XCTAssertEqual(changed["null-to"], .some(nil))
    }
}

private extension LocalEngine {
    func useRecipientStore() throws {
        let memory = try Store(path: ":memory:")
        try LocalEngine.prepareDatabase(memory)
        store = memory
    }
    func rawRun(_ sql: String, _ args: [SQLValue]) throws { _ = try db().run(sql, args) }
    func changedRecipients() throws -> [String: String?] {
        Dictionary(uniqueKeysWithValues: try changes(after: 0, since: .distantPast, limit: 10).items.map { ($0.id, $0.toAddr) })
    }
    func searchedRecipients(_ term: String, account: String) throws -> [String: String?] {
        Dictionary(uniqueKeysWithValues: try search(term, account: account).map { ($0.id, $0.toAddr) })
    }
}
