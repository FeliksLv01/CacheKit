import Foundation

struct SQLiteMigrator {
    private struct Migration {
        let identifier: String
        let migrate: (SQLiteDatabase) throws -> Void
    }

    private var migrations: [Migration] = []

    mutating func registerMigration(
        _ identifier: String,
        migrate: @escaping (SQLiteDatabase) throws -> Void
    ) {
        precondition(!migrations.contains { $0.identifier == identifier }, "Duplicate migration: \(identifier)")
        migrations.append(Migration(identifier: identifier, migrate: migrate))
    }

    func migrate<Storage: SQLiteReader & SQLiteWriter>(_ storage: Storage) throws {
        let appliedIdentifiers = try storage.read { database -> Set<String> in
            let tableExists = try SQLiteRow.fetchOne(
                database,
                sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'grdb_migrations'"
            ) != nil
            guard tableExists else { return [] }
            return Set(try SQLiteRow.fetchAll(
                database,
                sql: "SELECT identifier FROM grdb_migrations"
            ).map { row in
                let identifier: String = row["identifier"]
                return identifier
            })
        }

        for migration in migrations where !appliedIdentifiers.contains(migration.identifier) {
            try storage.write { database in
                try database.execute(sql: """
                    CREATE TABLE IF NOT EXISTS grdb_migrations (
                        identifier TEXT NOT NULL PRIMARY KEY
                    )
                    """)
                let isApplied = try SQLiteRow.fetchOne(
                    database,
                    sql: "SELECT 1 FROM grdb_migrations WHERE identifier = ?",
                    arguments: [migration.identifier]
                ) != nil
                guard !isApplied else { return }
                try migration.migrate(database)
                try database.execute(
                    sql: "INSERT INTO grdb_migrations(identifier) VALUES (?)",
                    arguments: [migration.identifier]
                )
            }
        }
    }
}
