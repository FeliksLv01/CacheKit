import Foundation

final class FileCacheIndexStore {
    static let fileName = "files.sqlite"
    private let databaseQueue: SQLiteDatabaseQueue

    init(directoryURL: URL) throws {
        var configuration = SQLiteConfiguration()
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA foreign_keys = ON")
        }
        databaseQueue = try SQLiteDatabaseQueue(
            path: directoryURL.appendingPathComponent(Self.fileName).path,
            configuration: configuration
        )

        var migrator = SQLiteMigrator()
        migrator.registerMigration("createFileCacheIndex") { database in
            try database.execute(sql: """
                CREATE TABLE cache_entry (
                    identifier TEXT PRIMARY KEY NOT NULL,
                    file_name TEXT NOT NULL UNIQUE,
                    file_size INTEGER NOT NULL,
                    last_access_at REAL NOT NULL,
                    access_order INTEGER NOT NULL
                );

                CREATE TABLE cache_alias (
                    cache_key TEXT PRIMARY KEY NOT NULL,
                    identifier TEXT NOT NULL REFERENCES cache_entry(identifier) ON DELETE CASCADE
                );

                CREATE INDEX cache_entry_lru ON cache_entry(last_access_at, access_order);
                CREATE INDEX cache_alias_identifier ON cache_alias(identifier);
                CREATE INDEX cache_access_order ON cache_entry(access_order);
                CREATE TABLE file_category (
                    identifier TEXT NOT NULL REFERENCES cache_entry(identifier) ON DELETE CASCADE,
                    name TEXT NOT NULL,
                    PRIMARY KEY (identifier, name)
                );
                """)
        }
        try migrator.migrate(databaseQueue)
    }

    func entries(limit: Int = -1, offset: Int = 0) throws -> [FileCacheEntry] {
        try databaseQueue.read { database in
            try SQLiteRow.fetchAll(database, sql: """
                SELECT identifier, file_name, file_size, last_access_at
                FROM cache_entry ORDER BY last_access_at, access_order LIMIT ? OFFSET ?
                """, arguments: [limit, offset]).map(Self.entry(from:))
        }
    }

    func totals() throws -> (size: Int64, count: Int, oldest: TimeInterval)? {
        try databaseQueue.read { database in
            guard let row = try SQLiteRow.fetchOne(database, sql: """
                SELECT SUM(file_size) AS size, COUNT(*) AS count, MIN(last_access_at) AS oldest
                FROM cache_entry HAVING COUNT(*) > 0
                """) else { return nil }
            return (row["size"], row["count"], row["oldest"])
        }
    }

    func entry(forKey key: String) throws -> FileCacheEntry? {
        try databaseQueue.read { database in
            try SQLiteRow.fetchOne(database, sql: """
                SELECT e.* FROM cache_alias a JOIN cache_entry e USING(identifier) WHERE a.cache_key = ?
                """, arguments: [key]).map(Self.entry(from:))
        }
    }

    func entry(identifier: String) throws -> FileCacheEntry? {
        try databaseQueue.read { database in
            try SQLiteRow.fetchOne(database, sql: "SELECT * FROM cache_entry WHERE identifier = ?",
                                   arguments: [identifier]).map(Self.entry(from:))
        }
    }

    func upsert(entry: FileCacheEntry, keys: Set<String>, category: String?) throws {
        try databaseQueue.write { database in
            try database.execute(
                sql: """
                    INSERT INTO cache_entry(identifier, file_name, file_size, last_access_at, access_order)
                    VALUES (?, ?, ?, ?, (SELECT COALESCE(MAX(access_order), 0) + 1 FROM cache_entry))
                    ON CONFLICT(identifier) DO UPDATE SET
                        file_name = excluded.file_name,
                        file_size = excluded.file_size,
                        last_access_at = excluded.last_access_at,
                        access_order = excluded.access_order
                    """,
                arguments: [entry.identifier, entry.fileName, entry.size, entry.lastAccessTime]
            )
            try upsertAliases(keys, identifier: entry.identifier, database: database)
            if let category, !category.isEmpty {
                try database.execute(sql: "INSERT OR IGNORE INTO file_category(identifier, name) VALUES (?, ?)",
                                     arguments: [entry.identifier, category])
            }
        }
    }

    func touch(identifier: String, keys: Set<String>, at timestamp: TimeInterval) throws {
        try databaseQueue.write { database in
            try database.execute(
                sql: """
                    UPDATE cache_entry SET last_access_at = ?,
                        access_order = (SELECT MAX(access_order) + 1 FROM cache_entry)
                    WHERE identifier = ?
                    """,
                arguments: [timestamp, identifier]
            )
            try upsertAliases(keys, identifier: identifier, database: database)
        }
    }

    func categories() throws -> [String: Set<String>] {
        try databaseQueue.read { database in
            var result: [String: Set<String>] = [:]
            for row in try SQLiteRow.fetchAll(database, sql: "SELECT identifier, name FROM file_category") {
                result[row["identifier"], default: []].insert(row["name"])
            }
            return result
        }
    }

    func detach(_ category: String, from identifier: String) throws {
        try databaseQueue.write {
            try $0.execute(sql: "DELETE FROM file_category WHERE identifier = ? AND name = ?",
                           arguments: [identifier, category])
        }
    }

    func remove(identifiers: [String]) throws {
        guard !identifiers.isEmpty else { return }
        try databaseQueue.write { database in
            for id in identifiers {
                try database.execute(sql: "DELETE FROM cache_entry WHERE identifier = ?", arguments: [id])
            }
        }
    }

    private func upsertAliases(_ keys: Set<String>, identifier: String, database: SQLiteDatabase) throws {
        for key in keys {
            try database.execute(
                sql: """
                    INSERT INTO cache_alias(cache_key, identifier)
                    VALUES (?, ?)
                    ON CONFLICT(cache_key) DO UPDATE SET identifier = excluded.identifier
                    """,
                arguments: [key, identifier]
            )
        }
    }

    private static func entry(from row: SQLiteRow) -> FileCacheEntry {
        FileCacheEntry(
            identifier: row["identifier"],
            fileName: row["file_name"],
            size: row["file_size"],
            lastAccessTime: row["last_access_at"]
        )
    }
}
