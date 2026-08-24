import Foundation

protocol SQLiteReader {
    func read<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result
}

protocol SQLiteWriter {
    func write<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result
}

final class SQLiteDatabasePool: SQLiteReader, SQLiteWriter, @unchecked Sendable {
    private struct Reader {
        let queue: DispatchQueue
        let database: SQLiteDatabase
    }

    private let writerQueue: DispatchQueue
    private let path: String
    private let writerConfiguration: SQLiteConfiguration
    private let readerConfiguration: SQLiteConfiguration
    private let maximumReaderCount: Int
    private var writerDatabase: SQLiteDatabase?
    private let readerLock = UnfairLock()
    private var readers: [Reader] = []
    private var readerUseCounts: [Int] = []
    private var nextReaderIndex = 0

    init(path: String, configuration: SQLiteConfiguration = SQLiteConfiguration()) throws {
        self.path = path
        writerConfiguration = configuration
        readerConfiguration = configuration.readerConfiguration()
        maximumReaderCount = max(1, configuration.maximumReaderCount)
        writerQueue = DispatchQueue(label: "com.cachekit.sqlite.writer")
        readers.reserveCapacity(maximumReaderCount)
        readerUseCounts.reserveCapacity(maximumReaderCount)
    }

    func read<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result {
        let (index, reader) = try checkoutReader()
        defer { releaseReader(at: index) }
        return try reader.queue.sync {
            try reader.database.readTransaction(body)
        }
    }

    func write<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result {
        try writerQueue.sync {
            try databaseForWriting().transaction(body)
        }
    }

    func writeWithoutTransaction<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result {
        try writerQueue.sync {
            try body(databaseForWriting())
        }
    }

    private func databaseForWriting() throws -> SQLiteDatabase {
        if let writerDatabase {
            return writerDatabase
        }
        let database = try SQLiteDatabase(path: path, configuration: writerConfiguration)
        writerDatabase = database
        return database
    }

    private func checkoutReader() throws -> (Int, Reader) {
        try readerLock.withLock {
            let index: Int
            if let availableIndex = readerUseCounts.firstIndex(of: 0) {
                index = availableIndex
            } else if readers.count < maximumReaderCount {
                index = readers.count
                readers.append(Reader(
                    queue: DispatchQueue(label: "com.cachekit.sqlite.reader.\(index)"),
                    database: try SQLiteDatabase(path: path, configuration: readerConfiguration)
                ))
                readerUseCounts.append(0)
            } else {
                index = nextReaderIndex
                nextReaderIndex = (nextReaderIndex + 1) % readers.count
            }
            readerUseCounts[index] += 1
            return (index, readers[index])
        }
    }

    private func releaseReader(at index: Int) {
        readerLock.withLock {
            readerUseCounts[index] -= 1
        }
    }
}

final class SQLiteDatabaseQueue: SQLiteReader, SQLiteWriter {
    private let queue = DispatchQueue(label: "com.cachekit.sqlite.queue")
    private let database: SQLiteDatabase

    init(path: String, configuration: SQLiteConfiguration = SQLiteConfiguration()) throws {
        database = try SQLiteDatabase(path: path, configuration: configuration)
    }

    func read<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result {
        try queue.sync {
            try body(database)
        }
    }

    func write<Result>(_ body: (SQLiteDatabase) throws -> Result) throws -> Result {
        try queue.sync {
            try database.transaction(body)
        }
    }
}
