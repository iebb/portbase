import XCTest
@preconcurrency import SwiftBSON
@testable import PortSQL

final class DataTransferServiceTests: XCTestCase {
    func testCSVPreservesNullMissingEmptyTextQuotesAndMultilineValues() throws {
        let writer = try DataExportWriter(format: .csv, progress: { _ in })
        defer { writer.discard() }
        writer.setColumns(["null", "empty", "literal", "missing", "literalMissing", "quoted"].map { QueryColumn(name: $0, type: "TEXT") })
        try writer.append(QueryRow(cells: [.null, .text(""), .text("NULL"), .json(#"{"$missing":true}"#), .text(#"\M"#), .text("a,\"日本語\"\r\nsecond line")]))
        let result = try writer.finish()
        let source = try DataTransferCodec.inspect(url: XCTUnwrap(result.fileURL), format: .csv, hasHeader: true, nullToken: "NULL")
        let row = try XCTUnwrap(source.preview.first)
        XCTAssertEqual(row.fields["null"], .null)
        XCTAssertEqual(row.fields["empty"], .text(""))
        XCTAssertEqual(row.fields["literal"], .text("NULL"))
        XCTAssertNil(row.fields["missing"])
        XCTAssertEqual(row.fields["literalMissing"], .text(#"\M"#))
        XCTAssertEqual(row.fields["quoted"], .text("a,\"日本語\"\r\nsecond line"))

        let document = try MongoExtendedJSON.decode(#"{"text":"123","int":{"$numberInt":"3"},"long":{"$numberLong":"3"},"date":{"$date":{"$numberLong":"1700000000123"}},"nested":{"$missing":true}}"#)
        let mongoWriter = try DataExportWriter(format: .csv, progress: { _ in })
        defer { mongoWriter.discard() }
        mongoWriter.setColumns(document.keys.map { QueryColumn(name: $0, type: "BSON") })
        try mongoWriter.append(QueryRow(cells: document.values.map { DataTransferCodec.mongoCSVCell($0) }))
        let mongoFile = try mongoWriter.finish()
        let mongoSource = try DataTransferCodec.inspect(url: XCTUnwrap(mongoFile.fileURL), format: .csv, hasHeader: true, nullToken: "NULL")
        let restored = try DataTransferCodec.mongoDocument(record: XCTUnwrap(mongoSource.preview.first),
            mappings: mongoSource.columnNames.map { DataImportColumnMapping(sourceName: $0, targetName: $0) }, row: 1)
        XCTAssertEqual(restored, document)
    }

    func testJSONImportPreservesNumericLexemesAndBSONAndRejectsBrokenArrays() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = #"[{"unsigned":18446744073709551615,"precise":12345678901234567890.123456789012345678,"nested":{"z":1,"a":2},"_id":{"$oid":"507f1f77bcf86cd799439011"},"bytes":{"$binary":{"base64":"AAEC","subType":"80"}}}]"#
        try text.write(to: url, atomically: true, encoding: .utf8)
        let source = try DataTransferCodec.inspect(url: url, format: .json, hasHeader: true, nullToken: "NULL")
        let row = try XCTUnwrap(source.preview.first)
        XCTAssertEqual(row.fields["unsigned"], .integer("18446744073709551615"))
        XCTAssertEqual(row.fields["precise"], .decimal("12345678901234567890.123456789012345678"))
        XCTAssertEqual(try DataTransferCodec.boundValue(row.fields["precise"]!, type: .decimal, column: "precise", row: 1),
                       .string("12345678901234567890.123456789012345678"))
        let mappings = ["_id", "bytes", "nested"].map { DataImportColumnMapping(sourceName: $0, targetName: $0) }
        let document = try DataTransferCodec.mongoDocument(record: row, mappings: mappings, row: 1)
        let expected = try MongoExtendedJSON.decode(#"{"_id":{"$oid":"507f1f77bcf86cd799439011"},"bytes":{"$binary":{"base64":"AAEC","subType":"80"}},"nested":{"z":1,"a":2}}"#)
        XCTAssertEqual(document, expected)
        for broken in ["[{},]", "[{} {}]", "{}{}", "[{}", "[1]"] {
            try broken.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try DataTransferCodec.inspect(url: url, format: .json, hasHeader: true, nullToken: "NULL"))
        }
        let plan = DataImportPlan(source: source, schemaName: "pub\"lic", tableName: "orders; DROP TABLE x", mappings: [DataImportColumnMapping(sourceName: "unsigned", targetName: "user\"value")])
        XCTAssertEqual(try plan.statement(engine: .postgresql), #"INSERT INTO "pub""lic"."orders; DROP TABLE x" ("user""value") VALUES ($1)"#)
        let wide = DataImportPlan(source: source, schemaName: "", tableName: "t", mappings: ["unsigned", "precise"].map { DataImportColumnMapping(sourceName: $0, targetName: $0) })
        XCTAssertEqual(try wide.statement(engine: .postgresql, rows: 3), #"INSERT INTO "t" ("unsigned", "precise") VALUES ($1, $2), ($3, $4), ($5, $6)"#)
        XCTAssertEqual(try wide.statement(engine: .mysql, rows: 2), "INSERT INTO `t` (`unsigned`, `precise`) VALUES (?, ?), (?, ?)")
        XCTAssertEqual(try wide.statement(engine: .mariadb), "INSERT INTO `t` (`unsigned`, `precise`) VALUES (?, ?)")
        XCTAssertEqual(DatabaseService.importBatchRows(columns: 6), 250)
        XCTAssertEqual(DatabaseService.importBatchRows(columns: 100), 50)
        XCTAssertEqual(DatabaseService.importBatchRows(columns: 4_096), 1, "A statement never binds more than the servers allow")
        XCTAssertEqual(DatabaseService.importBatchRows(columns: 0), 250)
    }

    func testTransfersRejectWritesAndUnconfirmedImportBeforeConnecting() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try "id\n1\n".write(to: url, atomically: true, encoding: .utf8)
        let source = try DataTransferCodec.inspect(url: url, format: .csv, hasHeader: true, nullToken: "NULL")
        let plan = DataImportPlan(source: source, schemaName: "", tableName: "test", mappings: [DataImportColumnMapping(sourceName: "id", targetName: "id")])
        for engine in DatabaseEngine.allCases {
            var profile = ConnectionProfile(name: "No network", engine: engine, host: "127.0.0.1", port: 1,
                username: "", password: "", database: "test", usesTLS: false)
            profile.isReadOnly = true
            do {
                _ = try await DatabaseService.shared.importData(plan: plan, profile: profile, database: "test", policy: .mutation())
                XCTFail("Read-only import must fail before opening a connection")
            } catch { XCTAssertTrue(error is DatabaseServiceError) }
            profile.isReadOnly = false
            do {
                _ = try await DatabaseService.shared.importData(plan: plan, profile: profile, database: "test", policy: .userQuery(confirmed: true))
                XCTFail("Import requires its explicit mutation policy")
            } catch { XCTAssertTrue(error is DatabaseServiceError) }
            let sql = engine == .mongodb ? #"{"delete":"test","deletes":[{"q":{},"limit":0}]}"# : "DELETE FROM test"
            do {
                _ = try await DatabaseService.shared.exportData(query: BoundQuery(sql: sql, values: []), profile: profile, database: "test", format: .json, policy: .readOnly)
                XCTFail("Export must reject writes before connecting")
            } catch { XCTAssertTrue(error is DatabaseServiceError) }
        }
    }

    func testMongoImportAndStreamingExportExceedDisplayLimit() async throws {
        guard let port = Int(ProcessInfo.processInfo.environment["PORTSQL_TEST_MONGODB_PORT"] ?? "") else {
            throw XCTSkip("Set PORTSQL_TEST_MONGODB_PORT to an isolated local MongoDB fixture.")
        }
        let profile = ConnectionProfile(name: "Transfer fixture", engine: .mongodb, host: "127.0.0.1", port: port,
            username: "", password: "", database: "portsql_codex_validation", usesTLS: false)
        let collection = "transfer_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let writer = try DataExportWriter(format: .csv, progress: { _ in })
        defer { writer.discard() }
        writer.setColumns([QueryColumn(name: "id", type: "INTEGER"), QueryColumn(name: "text", type: "TEXT")])
        for index in 0..<10_023 { try writer.append(QueryRow(cells: [.integer(String(index)), .text("row \(index)\n日本語")])) }
        let file = try writer.finish()
        let source = try DataTransferCodec.inspect(url: XCTUnwrap(file.fileURL), format: .csv, hasHeader: true, nullToken: "NULL")
        let plan = DataImportPlan(source: source, schemaName: "", tableName: collection,
            mappings: source.columnNames.map { DataImportColumnMapping(sourceName: $0, targetName: $0) })
        let drop = "{\"drop\":" + DataTransferCodec.jsonString(collection) + "}"
        do {
            let imported = try await DatabaseService.shared.importData(plan: plan, profile: profile, database: "portsql_codex_validation", policy: .mutation())
            XCTAssertEqual(imported.rowCount, 10_023)
            let query = BoundQuery(sql: "{\"find\":" + DataTransferCodec.jsonString(collection) + ",\"sort\":{\"id\":1}}", values: [])
            let exported = try await DatabaseService.shared.exportData(query: query, profile: profile, database: "portsql_codex_validation", format: .json, policy: .readOnly)
            let exportURL = try XCTUnwrap(exported.fileURL)
            defer { try? FileManager.default.removeItem(at: exportURL) }
            XCTAssertEqual(exported.rowCount, 10_023)
            let reader = try JSONRecordReader(url: exportURL)
            var count = 0
            var last = ""
            while let record = try reader.next() { count += 1; last = record }
            XCTAssertEqual(count, 10_023)
            XCTAssertEqual(try MongoExtendedJSON.decode(last)["id"]?.int64Value, 10_022)
            _ = try await DatabaseService.shared.execute(query: drop, profile: profile, policy: .mutation())
        } catch {
            _ = try? await DatabaseService.shared.execute(query: drop, profile: profile, policy: .mutation())
            throw error
        }
    }

    /// A file's rows go to MySQL, MariaDB and PostgreSQL several to a statement. Every value still arrives as
    /// it was written, and one row the table refuses leaves nothing behind.
    func testCopyToNewTablePreservesRowsAndRejectsOverwrite() async throws {
        guard let port = Int(ProcessInfo.processInfo.environment["PORTSQL_TEST_MYSQL_PORT"] ?? "") else {
            throw XCTSkip("Local MySQL fixture is not configured")
        }
        let profile = ConnectionProfile(name: "Copy fixture", engine: .mysql, host: "127.0.0.1", port: port,
            username: "test_username", password: "test_password", defaultDatabase: "test_database", transportSecurityMode: .plaintext)
        let service = DatabaseService.shared
        let name = "source_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let destination = "copy_" + name
        let sourceSQL = DataTransferCodec.identifier(name, engine: .mysql)
        let targetSQL = DataTransferCodec.identifier(destination, engine: .mysql)
        let cleanup = "DROP TABLE IF EXISTS \(sourceSQL), \(targetSQL)"
        _ = try await service.execute(query: "CREATE TABLE \(sourceSQL) (id INT, note VARCHAR(80))", profile: profile, policy: .mutation())
        do {
            _ = try await service.execute(query: "INSERT INTO \(sourceSQL) VALUES (?, ?), (?, ?)",
                values: [.integer(1), .string("O'Brien"), .integer(2), .null], profile: profile, policy: .mutation(expectedAffectedRows: 2))
            let schema = try await service.loadSchema(profile: profile)
            let table = try XCTUnwrap(schema.first { $0.name == name })
            let preview = try await service.previewCopy(from: profile, table: table, to: profile.duplicate(), name: destination)
            try await service.copyTable(preview, policy: .mutation())
            do {
                try await service.copyTable(preview, policy: .mutation())
                XCTFail("Existing tables must be preserved")
            } catch {}
            let copied = try await service.execute(query: "SELECT note FROM \(targetSQL) ORDER BY id", profile: profile, policy: .readOnly)
            XCTAssertEqual(copied.rows.map(\.cells), [[.text("O'Brien")], [.null]])
        } catch {
            _ = try? await service.execute(query: cleanup, profile: profile, policy: .mutation())
            throw error
        }
        _ = try await service.execute(query: cleanup, profile: profile, policy: .mutation())
    }

    func testSQLImportSendsRowsInBatchesAndRollsBackWhole() async throws {
        var exercised = false
        for engine in [DatabaseEngine.mysql, .mariadb, .postgresql] {
            let key = engine == .mariadb ? "PORTBASE_TEST_MARIADB_PORT" : engine == .mysql ? "PORTSQL_TEST_MYSQL_PORT" : "PORTSQL_TEST_POSTGRES_PORT"
            guard let raw = ProcessInfo.processInfo.environment[key], let port = Int(raw) else { continue }
            exercised = true
            let profile = ConnectionProfile(name: "Disposable import fixture", engine: engine, host: "127.0.0.1", port: port,
                username: "test_username", password: "test_password", defaultDatabase: "test_database", transportSecurityMode: .plaintext)
            let service = DatabaseService.shared
            let table = "portsql_import_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            func run(_ sql: String) async throws -> QueryResultTable {
                try await service.execute(query: sql, profile: profile, database: "test_database", policy: .mutation())
            }
            let timestamp = engine == .postgresql ? "TIMESTAMP" : "DATETIME"
            _ = try await run("CREATE TABLE \(table) (id INTEGER PRIMARY KEY, name VARCHAR(200) NOT NULL, amount DECIMAL(30, 10), seen \(timestamp), active BOOLEAN, note TEXT)")
            do {
                // More rows than fit in one statement, and not a whole number of statements.
                let count = 2_317
                let writer = try DataExportWriter(format: .csv, progress: { _ in })
                defer { writer.discard() }
                writer.setColumns(["id", "name", "amount", "seen", "active", "note"].map { QueryColumn(name: $0, type: "TEXT") })
                for index in 0..<count {
                    try writer.append(QueryRow(cells: [
                        .integer(String(index)), .text(index == 7 ? "O'Brien, \"Bob\"\n日本語 \\ 🦊" : "name \(index)"),
                        index % 5 == 0 ? .null : .decimal("\(index).0000000001"), .text("2026-01-05 10:20:30"),
                        .text(index % 2 == 0 ? "1" : "0"), index % 3 == 0 ? .null : .text(index % 3 == 1 ? "" : "NULL"),
                    ]))
                }
                let file = try writer.finish()
                let source = try DataTransferCodec.inspect(url: XCTUnwrap(file.fileURL), format: .csv, hasHeader: true, nullToken: "NULL")
                let plan = DataImportPlan(source: source, schemaName: "", tableName: table,
                    mappings: source.columnNames.map { DataImportColumnMapping(sourceName: $0, targetName: $0) })
                let started = Date()
                let imported = try await service.importData(plan: plan, profile: profile, database: "test_database", policy: .mutation())
                print("IMPORT \(engine) \(count) rows: \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
                XCTAssertEqual(imported.rowCount, count)

                let totals = try await service.execute(query: "SELECT COUNT(*), COUNT(amount), COUNT(note), SUM(CASE WHEN note = '' THEN 1 ELSE 0 END), SUM(CASE WHEN active THEN 1 ELSE 0 END), MAX(id) FROM \(table)",
                                                       profile: profile, database: "test_database", policy: .readOnly)
                XCTAssertEqual(totals.rows.first?.cells.map(\.displayValue), ["2317", "1853", "1544", "772", "1159", "2316"], "\(engine)")
                let rows = try await service.execute(query: "SELECT name, amount, seen, note FROM \(table) WHERE id IN (7, 2314) ORDER BY id",
                                                     profile: profile, database: "test_database", policy: .readOnly)
                XCTAssertEqual(rows.rows.first?.cells[0].displayValue, "O'Brien, \"Bob\"\n日本語 \\ 🦊", "\(engine)")
                XCTAssertEqual(rows.rows.first?.cells[1].displayValue, "7.0000000001", "\(engine)")
                XCTAssertEqual(rows.rows.first?.cells[2].displayValue.prefix(19), "2026-01-05 10:20:30", "\(engine)")
                XCTAssertEqual(rows.rows.last?.cells[0].displayValue, "name 2314", "\(engine)")
                XCTAssertEqual(rows.rows.last?.cells[3], .text(""), "\(engine): empty text is not NULL")

                // The same file again: every id is taken, and the first statement's refusal undoes the import.
                do {
                    _ = try await service.importData(plan: plan, profile: profile, database: "test_database", policy: .mutation())
                    XCTFail("\(engine): a duplicate key was accepted")
                } catch {}
                // A file whose last row alone is refused leaves none of the rows before it.
                _ = try await run("DELETE FROM \(table) WHERE id < 2316")
                do {
                    _ = try await service.importData(plan: plan, profile: profile, database: "test_database", policy: .mutation())
                    XCTFail("\(engine): a duplicate key was accepted")
                } catch {
                    XCTAssertTrue(DatabaseErrorFormatter.message(for: error).contains("2316"), "\(engine): the server's own message names the row. \(DatabaseErrorFormatter.message(for: error))")
                    // The reason every screen describes a failure through the formatter: PostgreSQL's driver keeps
                    // what its server said out of the error's own description.
                    if engine == .postgresql {
                        XCTAssertFalse(error.localizedDescription.contains("duplicate key"), error.localizedDescription)
                        XCTAssertTrue(DatabaseErrorFormatter.message(for: error).contains("duplicate key"))
                    }
                }
                let left = try await service.execute(query: "SELECT COUNT(*) FROM \(table)", profile: profile, database: "test_database", policy: .readOnly)
                XCTAssertEqual(left.rows.first?.cells.first?.displayValue, "1", "\(engine)")
                _ = try await run("DROP TABLE \(table)")
            } catch {
                _ = try? await run("DROP TABLE \(table)")
                throw error
            }
        }
        if !exercised { throw XCTSkip("Local relational fixtures are not configured") }
    }
}
