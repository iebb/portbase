import XCTest
import NIOCore
@testable import PortSQL

final class WorkspaceToolsTests: XCTestCase {
    func testMaskingRemovesOtherRepresentationsAndPreservesOriginal() throws {
        var table = QueryResultTable.empty
        table.columns = [.init(name: "name", type: "text"), .init(name: "data", type: "blob")]
        table.rows = [.init(cells: [.null, .binary(Data([1]))])]
        table.documents = ["private"]
        let masked = table.masking(["data"])
        XCTAssertNil(masked.documents)
        XCTAssertEqual(masked.rows[0].cells, [.null, .text("••••")])
        XCTAssertEqual(table.rows[0].cells[1], .binary(Data([1])))
        for format in [QueryResultExportFormat.csv, .json] {
            let maskedURL = try XCTUnwrap(QueryResultExportService.write(masked, format: format, masked: true))
            let originalURL = try XCTUnwrap(QueryResultExportService.write(table, format: format))
            XCTAssertNotEqual(maskedURL, originalURL)
            let exported = try String(contentsOf: maskedURL, encoding: .utf8)
            XCTAssertFalse(exported.contains("private"))
            XCTAssertTrue(exported.contains("••••"))
        }
    }

    func testComparisonMatchesKeysAndRejectsDuplicatesAndNulls() throws {
        var first = QueryResultTable.empty
        first.columns = [.init(name: "id", type: "int"), .init(name: "name", type: "text")]
        first.rows = [.init(cells: [.integer("1"), .null]), .init(values: ["2", "second"])]
        var second = first
        second.rows.reverse()
        XCTAssertEqual(ResultDifference.changes(first, second, key: 0)?.count, 0)
        second.rows[1].cells[1] = .text("")
        XCTAssertEqual(ResultDifference.changes(first, second, key: 0)?.map(\.id), [.integer("1")])
        second.rows[1].cells[0] = .null
        XCTAssertNil(ResultDifference.changes(first, second, key: 0))
        second.rows[1] = second.rows[0]
        XCTAssertNil(ResultDifference.changes(first, second, key: 0))
        XCTAssertEqual(ResultDifference.changes(first, second, key: nil)?.count, 1)
    }

    func testMonitorQueriesAndSlowLogAreReadOnlyAndBounded() throws {
        for engine in DatabaseEngine.allCases {
            for report in MonitorQuery.reports(for: engine) {
                XCTAssertTrue(SQLSafetyService.isReadOnlySQL(report.sql, engine: engine), report.sql)
            }
        }
        for sql in ["SLOWLOG RESET", "SLOWLOG GET -1", "SLOWLOG GET 101", "SLOWLOG GET"] {
            XCTAssertThrowsError(try RedisCommandService.parse(sql))
        }
        let command = try RedisCommandService.parse("SLOWLOG GET 25")
        let reply = RedisReply.array([.array([.integer(3), .integer(4), .integer(5),
            .array([.bulk(Data("SET".utf8)), .bulk(Data("secret".utf8))])])])
        let result = try RedisDatabaseClient.makeResult(reply: reply, command: command)
        XCTAssertEqual(result.rows.first?.values, ["3", "4", "5", "SET"])
    }

    func testShortcutsRequireApprovalForExactReadOnlyQueryAndConnection() throws {
        var profile = ConnectionProfile(name: "Test", engine: .postgresql, host: "db.example", port: 5432,
                                        username: "reader", password: "", database: "app", isReadOnly: true)
        var query = SavedQuerySnippet(title: "Count", sql: "SELECT 1", bookmarkID: profile.id)
        let original = try XCTUnwrap(ApprovedQuery.fingerprint(query, profile: profile))
        profile.host = "other.example"
        XCTAssertNotEqual(ApprovedQuery.fingerprint(query, profile: profile), original)
        profile.host = "db.example"
        query.sql = "SELECT 2"
        XCTAssertNotEqual(ApprovedQuery.fingerprint(query, profile: profile), original)
        for text in ["DELETE FROM demo", "SELECT :value", "SELECT 1; SELECT 2"] {
            query.sql = text
            XCTAssertNil(ApprovedQuery.fingerprint(query, profile: profile))
        }
        query.sql = "SELECT 1"
        profile.isReadOnly = false
        XCTAssertNil(ApprovedQuery.fingerprint(query, profile: profile))
    }

    func testTableCopyChecksTypesNamesAndTruncation() throws {
        let source = ConnectionProfile(name: "Source", engine: .postgresql, host: "db.example", port: 5432,
                                       username: "reader", password: "", database: "app")
        let target = source.duplicate()
        var table = QueryResultTable.empty
        table.columns = [.init(name: "a\"b", type: "text")]
        func plan(_ type: String) -> TableCopy {
            TableCopy(source: source, destination: target, schema: "public", name: "order", rows: table, types: [type])
        }
        XCTAssertEqual(try plan("text").ddl(), #"CREATE TABLE "public"."order" ("a""b" text)"#)
        XCTAssertTrue(plan("text").insert(2).hasSuffix("VALUES ($1), ($2)"))
        XCTAssertTrue(TableCopy.allowed("numeric(12,2)"))
        XCTAssertFalse(TableCopy.allowed("text DEFAULT current_user"))
        XCTAssertThrowsError(try plan("text); DROP TABLE t; --").ddl())
        table.isTruncated = true
        XCTAssertThrowsError(try plan("text").ddl())
    }

    func testSFTPDirectoryDecodingRejectsUnsafeNamesAndTruncatedPackets() throws {
        for name in ["", ".", "..", "../a", "a/b", "\0", "a\nb"] { XCTAssertFalse(SFTPEntry.validName(name)) }
        var packet = ByteBuffer()
        packet.writeInteger(UInt32(1))
        packet.writeInteger(UInt32(3))
        packet.writeString("dir")
        packet.writeInteger(UInt32(0))
        packet.writeInteger(UInt32(4))
        XCTAssertThrowsError(try SFTPClient.entries(packet))
        packet.writeInteger(UInt32(0o40755))
        let entry = try XCTUnwrap(SFTPClient.entries(packet).first)
        XCTAssertTrue(entry.directory)
        XCTAssertEqual(entry.name, "dir")
    }

    func testLineNavigationAndCommentsPreserveUTF16AndCRLF() throws {
        let text = "  SELECT '🦊';\r\nSELECT 2;\r\n"
        let firstLength = "  SELECT '🦊';\r\n".utf16.count
        XCTAssertEqual(SQLEditingService.lineStarts(in: text), [0, firstLength, text.utf16.count])
        let edit = try XCTUnwrap(SQLEditingService.toggleLineComments(text, selection: NSRange(location: 0, length: firstLength)))
        XCTAssertEqual(edit.text, "  -- SELECT '🦊';\r\nSELECT 2;\r\n")
        let restored = try XCTUnwrap(SQLEditingService.toggleLineComments(edit.text, selection: edit.selection))
        XCTAssertEqual(restored.text, text)
        XCTAssertNil(SQLEditingService.toggleLineComments(text, selection: NSRange(location: text.utf16.count + 1, length: 0)))
    }

    func testCommentedWriteIsReadOnlyAcrossSupportedSQLDialects() throws {
        for engine in [DatabaseEngine.mysql, .mariadb, .postgresql, .sqlite, .clickhouse] {
            let original = "UPDATE users SET active = 1;\nSELECT 1;"
            let edit = try XCTUnwrap(SQLEditingService.toggleLineComments(original, selection: NSRange(location: 0, length: 0)))
            XCTAssertEqual(edit.text, "-- UPDATE users SET active = 1;\nSELECT 1;")
            XCTAssertTrue(SQLSafetyService.isReadOnlySQL(edit.text, engine: engine))
            XCTAssertFalse(SQLSafetyService.isReadOnlySQL(original, engine: engine))
        }
    }

    func testLoadedRowFiltersCombineConditionsAndCompareByType() {
        var result = QueryResultTable.empty
        result.columns = [QueryColumn(name: "amount", type: "numeric"), QueryColumn(name: "placed_at", type: "timestamp"), QueryColumn(name: "note", type: "text")]
        result.rows = [
            QueryRow(cells: [.decimal("9"), .dateTime("2026-01-05 10:00:00"), .text("item10")]),
            QueryRow(cells: [.decimal("10"), .dateTime("2026-02-01 00:00:00"), .null]),
            QueryRow(cells: [.decimal("1e200"), .dateTime("2025-12-31 23:59:59"), .text("item2")]),
            QueryRow(cells: [.null, .dateTime("2026-03-01 00:00:00"), .text("x")]),
        ]
        XCTAssertEqual(LoadedResultFilter(column: 0, mode: .greaterThan, text: "9.5").matchingRows(in: result), [1, 2],
                       "Numbers compare by value, at any size, not as text; NULL is neither greater nor less")
        XCTAssertEqual(LoadedResultFilter(column: 1, mode: .lessThan, text: "2026-01-31").matchingRows(in: result), [0, 2])
        XCTAssertEqual(LoadedResultFilter(column: 2, mode: .notNull).matchingRows(in: result), [0, 2, 3])
        let combined = LoadedResultFilter(column: 0, mode: .greaterThan, text: "5")
            .adding(.init(column: 1, mode: .greaterThan, text: "2026-01-01"))
        XCTAssertEqual(combined.matchingRows(in: result), [0, 1], "Every condition must hold")
        XCTAssertEqual(LoadedResultFilter().adding(.init(column: 2, mode: .null)).conditions.count, 1, "An empty first condition is replaced")
        XCTAssertEqual(LoadedResultSort(column: 0).ordered(Array(result.rows.indices), in: result), [0, 1, 2, 3], "Exact numbers sort past Decimal's range")
    }

    @MainActor func testHistoryKeepsTwoThousandRunsAndSurvivesReopening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WorkspaceLibraryStore(directory: directory, cloudSyncEnabled: false)
        for index in 0..<(WorkspaceLibraryStore.historyLimit + 5) {
            store.addHistory(QueryHistoryEntry(title: "Q\(index)", sql: "SELECT \(index)", connectionName: "Fixture", summary: ""))
        }
        XCTAssertEqual(store.history.count, 2_000)
        XCTAssertEqual(store.history.first?.title, "Q2004")
        XCTAssertEqual(store.history.last?.title, "Q5", "The oldest runs go first")
        let reopened = WorkspaceLibraryStore(directory: directory, cloudSyncEnabled: false)
        XCTAssertEqual(reopened.history.count, 2_000, "Reopening waits for the background write")
        XCTAssertEqual(reopened.history.first?.title, "Q2004")
    }

    func testLoadedRowFilteringDistinguishesNullEmptyTextAndEmptyBinary() {
        var result = QueryResultTable.empty
        result.columns = [QueryColumn(name: "id", type: "integer"), QueryColumn(name: "value", type: "text")]
        result.rows = [QueryRow(cells: [.integer("1"), .null]), QueryRow(cells: [.integer("2"), .text("")]),
                       QueryRow(cells: [.integer("3"), .text("NULL")]), QueryRow(cells: [.integer("4"), .binary(Data())]),
                       QueryRow(cells: [.integer("5"), .text("Hello 🦊")])]
        XCTAssertEqual(LoadedResultFilter(column: 1, mode: .null).matchingRows(in: result), [0])
        XCTAssertEqual(LoadedResultFilter(column: 1, mode: .emptyText).matchingRows(in: result), [1])
        XCTAssertEqual(LoadedResultFilter(column: 1, mode: .equals, text: "NULL").matchingRows(in: result), [2])
        let indices = LoadedResultFilter(column: 1, text: "hello").matchingRows(in: result)
        XCTAssertEqual(indices, [4])
        var filtered = result; filtered.rows = indices.map { result.rows[$0] }
        let copied = ResultGridClipboard.payload(result: filtered, visibleColumns: [1, 0], selection: .init(anchor: .init(row: 0, column: 0), end: .init(row: 0, column: 1)))
        XCTAssertEqual(copied.rows[0].cells, [.text("Hello 🦊"), .integer("5")])
        XCTAssertEqual(filtered.rows[0].id, result.rows[4].id)
    }

    func testJSONFormattingPreservesNumericTokensFieldOrderAndStringEscapes() {
        let json = #"{"z":9223372036854775807123,"a":1.2300e+50,"text":"a \" b","array":[null,""]}"#
        let formatted = ResultInspectionService.formattedJSON(json)
        XCTAssertTrue(formatted.contains("9223372036854775807123"))
        XCTAssertTrue(formatted.contains("1.2300e+50"))
        XCTAssertTrue(formatted.contains(#""text": "a \" b""#))
        XCTAssertLessThan(formatted.range(of: "\"z\"")!.lowerBound, formatted.range(of: "\"a\"")!.lowerBound)
        let deep = String(repeating: "[", count: 100) + "0" + String(repeating: "]", count: 100)
        XCTAssertEqual(ResultInspectionService.formattedJSON(deep), deep)
    }

    func testScriptImportChecksEncodingSizeAndExportsEngineExtensions() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("\u{FEFF}SELECT '🦊';\r\n".utf8).write(to: file)
        XCTAssertEqual(try ScriptFileService.read(file), "SELECT '🦊';\r\n")
        try Data([0, 255, 254]).write(to: file)
        XCTAssertThrowsError(try ScriptFileService.read(file))
        try Data(repeating: 65, count: ScriptFileService.maximumBytes + 1).write(to: file)
        XCTAssertThrowsError(try ScriptFileService.read(file))
        for (engine, suffix) in [(DatabaseEngine.postgresql, "sql"), (.mongodb, "json"), (.redis, "redis")] {
            let exported = try ScriptFileService.export("example\n", engine: engine)
            defer { try? FileManager.default.removeItem(at: exported) }
            XCTAssertEqual(exported.pathExtension, suffix)
            XCTAssertEqual(try ScriptFileService.read(exported), "example\n")
        }
        let bytes = Data([0, 255, 128])
        let binary = try ResultInspectionService.export(.binary(bytes))
        defer { try? FileManager.default.removeItem(at: binary) }
        XCTAssertEqual(try Data(contentsOf: binary), bytes)
    }

    func testDuplicatedConnectionHasIndependentIdentityAndRedactedSecrets() throws {
        let original = ConnectionProfile(name: "Production", engine: .postgresql, host: "db.example", port: 5432,
            username: "reader", password: "fixture-password", database: "app", transportSecurityMode: .privateCA,
            privateCACertificate: "fixture-ca", isReadOnly: true, usesSSHTunnel: true, sshPrivateKey: "fixture-key")
        let copy = original.duplicate()
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.password, original.password)
        XCTAssertEqual(copy.privateCACertificate, original.privateCACertificate)
        XCTAssertEqual(copy.sshPrivateKey, original.sshPrivateKey)
        XCTAssertTrue(copy.isReadOnly)
        let encoded = String(decoding: try JSONEncoder().encode(copy), as: UTF8.self)
        for secret in ["fixture-password", "fixture-ca", "fixture-key"] { XCTAssertFalse(encoded.contains(secret)) }
    }

    @MainActor func testLibraryMigratesOldEntriesAndPersistsEditedContextAndOutcomes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let snippetID = UUID()
        let old = "[{\"id\":\"\(snippetID)\",\"title\":\"Old\",\"sql\":\"SELECT 1\",\"note\":\"\",\"createdAt\":\"2026-09-22T00:00:00Z\"}]"
        try Data(old.utf8).write(to: directory.appendingPathComponent("query-snippets.json"))
        let store = WorkspaceLibraryStore(directory: directory, cloudSyncEnabled: false)
        var snippet = try XCTUnwrap(store.snippets.first)
        XCTAssertNil(snippet.engine)
        snippet.title = "New title"; snippet.note = "Useful note"; snippet.bookmarkID = UUID(); snippet.database = "test"; snippet.engine = .postgresql
        store.updateSnippet(snippet)
        store.addHistory(QueryHistoryEntry(title: "Query", sql: "SELECT 1", connectionName: "Fixture", summary: "OK", duration: 0.125, outcome: .succeeded))
        store.addHistory(QueryHistoryEntry(title: "Query", sql: "SELECT 1", connectionName: "Fixture", summary: "Error", duration: 0.25, outcome: .failed))
        let reloaded = WorkspaceLibraryStore(directory: directory, cloudSyncEnabled: false)
        var expected = snippet
        expected.updatedAt = reloaded.snippets.first?.updatedAt
        XCTAssertNotNil(expected.updatedAt)
        XCTAssertEqual(reloaded.snippets.first, expected)
        XCTAssertEqual(reloaded.history.map(\.outcome), [.failed, .succeeded])
        XCTAssertEqual(reloaded.history.first?.duration, 0.25)
    }

    @MainActor func testUnavailableQueryContextDoesNotReplaceTheActiveDraft() {
        let workspace = WorkspaceViewModel()
        workspace.queryText = "SELECT 'active draft'"
        let missing = QueryHistoryEntry(title: "Missing", sql: "DROP TABLE users", connectionName: "Gone", summary: "", bookmarkID: UUID(), database: "other", engine: .mysql)
        XCTAssertFalse(workspace.apply(history: missing))
        XCTAssertEqual(workspace.queryText, "SELECT 'active draft'")
        XCTAssertNotNil(workspace.errorMessage)
    }

    func testMongoIndexInspectorPreservesCompoundKeyOrderAndOptions() throws {
        let json = #"{"name":"region_date","key":{"region":1,"date":-1},"unique":true,"sparse":false,"hidden":true,"expireAfterSeconds":{"$numberLong":"3600"},"partialFilterExpression":{"active":true}}"#
        let index = try MongoIndexDescriptor(json: json)
        XCTAssertEqual(index.fields.map(\.name), ["region", "date"])
        XCTAssertEqual(index.fields.map(\.direction), ["1", "-1"])
        XCTAssertTrue(index.unique); XCTAssertTrue(index.hidden); XCTAssertFalse(index.sparse)
        XCTAssertEqual(index.expiration, "3600")
        XCTAssertEqual(index.json, json)
        XCTAssertTrue(try MongoIndexDescriptor(json: #"{"name":"_id_","key":{"_id":1}}"#).unique)
        let query = MongoQueryService.template("listIndexes", collection: "a\"b")
        XCTAssertTrue(SQLSafetyService.isReadOnlySQL(query, engine: .mongodb))
        XCTAssertThrowsError(try MongoIndexDescriptor(json: #"{"name":"broken"}"#))
    }
}
