import SwiftUI

enum MonitorQuery {
    static func reports(for engine: DatabaseEngine) -> [(title: String, sql: String)] {
        switch engine {
        case .postgresql:
            return [
                (L10n.text("Connections"), "SELECT pid, datname, usename, state, client_addr, backend_start FROM pg_catalog.pg_stat_activity ORDER BY backend_start"),
                (L10n.text("Running Queries"), "SELECT pid, now() - query_start AS elapsed, wait_event, query FROM pg_catalog.pg_stat_activity WHERE state = 'active' AND pid <> pg_backend_pid() ORDER BY query_start"),
                (L10n.text("Locks"), "SELECT pid, locktype, mode, granted, relation, pg_blocking_pids(pid) AS blockers FROM pg_catalog.pg_locks ORDER BY granted, pid"),
                (L10n.text("Replication"), "SELECT application_name, state, write_lag, flush_lag, replay_lag FROM pg_catalog.pg_stat_replication")
            ]
        case .mysql, .mariadb:
            return [
                (L10n.text("Connections"), "SHOW FULL PROCESSLIST"),
                (L10n.text("Running Queries"), "SELECT ID, USER, DB, TIME, STATE, INFO FROM information_schema.PROCESSLIST WHERE COMMAND <> 'Sleep' AND ID <> CONNECTION_ID() ORDER BY TIME DESC"),
                (L10n.text("Locks"), engine == .mysql ? "SELECT * FROM performance_schema.data_lock_waits" : "SELECT * FROM information_schema.INNODB_LOCK_WAITS"),
                (L10n.text("Replication"), engine == .mysql ? "SHOW REPLICA STATUS" : "SHOW SLAVE STATUS")
            ]
        case .redis:
            return [("INFO", "INFO"), ("MEMORY", "INFO MEMORY"), ("KEYSPACE", "INFO KEYSPACE"),
                    ("SLOWLOG", "SLOWLOG GET 25"), (L10n.text("Replication"), "INFO REPLICATION")]
        default: return []
        }
    }

    static func redisSummary(_ input: QueryResultTable) -> QueryResultTable {
        let metrics = ["used_memory_human", "maxmemory_human", "connected_clients", "keyspace_hits",
                       "keyspace_misses", "expired_keys", "evicted_keys", "instantaneous_ops_per_sec"]
        var table = input
        table.rows = input.rows.filter { row in
            guard row.cells.count == 2 else { return false }
            let field = row.cells[0].displayValue
            return metrics.contains(field) || field.hasPrefix("db")
        }
        func value(_ name: String) -> Double? {
            table.rows.first { $0.cells[0].displayValue == name }.flatMap { Double($0.cells[1].displayValue) }
        }
        if let hits = value("keyspace_hits"), let misses = value("keyspace_misses"), hits + misses > 0 {
            let ratio = (hits / (hits + misses)).formatted(.percent.precision(.fractionLength(2)))
            table.rows.insert(QueryRow(values: ["hit_rate", ratio]), at: 0)
        }
        return table
    }
}

struct ServerMonitor: View {
    let profile: ConnectionProfile
    @State private var index = 0
    @State private var request = UUID()
    @State private var result: QueryResultTable?
    @State private var failure: String?

    var body: some View {
        let reports = MonitorQuery.reports(for: profile.engine)
        PortbaseSheet(L10n.text("Server Monitor"), subtitle: profile.name) {
            VStack {
                HStack {
                    Picker("Report", selection: $index) {
                        ForEach(reports.indices, id: \.self) { position in
                            Text(verbatim: reports[position].title).tag(position)
                        }
                    }
                    .onChange(of: index) { request = UUID() }
                    Button("Refresh", systemImage: "arrow.clockwise") { request = UUID() }
                        .frame(minHeight: Sizes.control)
                }
                if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                else if let result {
                    Text(L10n.plural("row_count", count: result.rows.count) + (result.isTruncated == true ? "+" : ""))
                        .foregroundStyle(.secondary)
                    ResultGridView(result: result, fillsAvailableSpace: true).id(request)
                } else { ProgressView() }
            }
            .padding()
            .task(id: request) {
                result = nil
                failure = nil
                guard reports.indices.contains(index) else { return }
                let sql = reports[index].sql
                do {
                    let table = try await DatabaseService.shared.execute(query: sql, profile: profile, policy: .readOnly)
                    try Task.checkCancellation()
                    result = sql == "INFO" ? MonitorQuery.redisSummary(table) : table
                } catch {
                    if !Task.isCancelled { failure = DatabaseErrorFormatter.message(for: error) }
                }
            }
        }
        .portbaseDesktopSheetSize(width: 860, height: 530)
    }
}
