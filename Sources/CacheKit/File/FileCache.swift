import Foundation

public final class FileCache: @unchecked Sendable {
    public let async: FileCacheAsync

    public static func hasIndex(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(FileCacheIndexStore.fileName).path)
    }

    private let fileStore: FileCacheFileStore
    private let indexStore: FileCacheIndexStore
    private let evictionPolicy: FileCacheLRUEvictionPolicy
    private let now: @Sendable () -> Date
    private let coordinator: DiskCoordinator
    private var queue: DispatchQueue { coordinator.fileQueue }

    public init(
        configuration: FileCacheConfiguration,
        fileManager: FileManager = .default,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        let root = configuration.directoryURL.standardizedFileURL
        let files = FileCacheFileStore(directoryURL: root, fileManager: fileManager)
        try files.prepare()
        let shared = DiskCoordinatorRegistry.shared.coordinator(for: root)
        do {
            indexStore = try shared.fileQueue.sync {
                try FileCacheIndexStore(directoryURL: root)
            }
        } catch {
            DiskCoordinatorRegistry.shared.releaseCoordinator(for: root)
            throw error
        }
        fileStore = files
        coordinator = shared
        evictionPolicy = FileCacheLRUEvictionPolicy(configuration: configuration)
        self.now = now
        async = FileCacheAsync()
        async.bind(cache: self)

        try queue.sync {
            var retained: Set<String> = []
            var invalid: [String] = []
            for entry in try indexStore.entries() {
                if files.isValidPath(entry.fileName, identifier: entry.identifier),
                   files.isUsableFile(url(entry), recordedSize: entry.size) {
                    retained.insert(entry.fileName)
                } else {
                    invalid.append(entry.identifier)
                }
            }
            try indexStore.remove(identifiers: invalid)
            try files.removeOrphanedFiles(retaining: retained, imports: shared.pendingImports)
            try trimUnlocked()
        }
    }

    deinit {
        DiskCoordinatorRegistry.shared.releaseCoordinator(for: fileStore.directoryURL)
    }

    private func url(_ entry: FileCacheEntry) -> URL {
        fileStore.fileURL(fileName: entry.fileName)
    }

    public func fileURL(for keys: [String]) throws -> URL? {
        try queue.sync { try lookup(keys).map(url) }
    }

    public func fileURL(forKey key: String) throws -> URL? {
        try fileURL(for: [key])
    }

    /// Check availability without extending the expiration or changing LRU order.
    public func contains(_ keys: [String]) throws -> Bool {
        try queue.sync { try lookup(keys, touch: false) != nil }
    }

    @discardableResult
    public func bind(keys: [String], toAnyExistingKey existingKeys: [String]) throws -> URL? {
        let aliases = Set(keys.filter { !$0.isEmpty })
        guard !aliases.isEmpty else { return nil }
        return try queue.sync { try lookup(existingKeys, aliases: aliases).map(url) }
    }

    private func lookup(_ keys: [String], touch: Bool = true, aliases: Set<String> = []) throws -> FileCacheEntry? {
        let date = now()
        for key in keys where !key.isEmpty {
            guard let entry = try indexStore.entry(forKey: key) else { continue }
            let expired = evictionPolicy.isExpired(lastAccess: entry.lastAccessTime, at: date)
            if !fileStore.isUsableFile(url(entry), recordedSize: entry.size)
                || (expired && !coordinator.fileLeases.values.contains(entry.identifier)) {
                try discard(entry)
                continue
            }
            if touch {
                try indexStore.touch(identifier: entry.identifier, keys: aliases, at: date.timeIntervalSince1970)
            }
            return entry
        }
        return nil
    }

    @discardableResult
    public func storeFile(at sourceURL: URL, forKey key: String) throws -> URL {
        guard !key.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        return try importFile(from: sourceURL, keys: [key], fileExtension: sourceURL.pathExtension, moveSource: true)
    }

    @discardableResult
    public func importFile(
        from sourceURL: URL, keys: [String], fileExtension: String = "", fileName: String? = nil,
        moveSource: Bool = false, category: String? = nil
    ) throws -> URL {
        try commit(sourceURL, keys: keys, fileExtension: fileExtension, fileName: fileName,
                   moveSource: moveSource, category: category, result: url)
    }

    /// Import and protect the resulting URL without an eviction window.
    public func importAndAcquire(
        from sourceURL: URL, keys: [String], fileExtension: String = "", fileName: String? = nil,
        moveSource: Bool = false, category: String? = nil
    ) throws -> FileCacheAccess {
        try commit(sourceURL, keys: keys, fileExtension: fileExtension, fileName: fileName,
                   moveSource: moveSource, category: category, result: lease)
    }

    private func commit<Result>(
        _ source: URL, keys: [String], fileExtension: String, fileName: String?, moveSource: Bool, category: String?,
        result: (FileCacheEntry) -> Result
    ) throws -> Result {
        let primaryKey = keys.first { !$0.isEmpty }
        if let fileName, !FileCacheFileStore.isSafeName(fileName) || primaryKey == nil {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        // Copy and hash a stable snapshot without blocking reads or other imports.
        let temporary = fileStore.temporaryURL()
        let name = temporary.lastPathComponent
        queue.sync { _ = coordinator.pendingImports.insert(name) }
        defer {
            try? fileStore.removeFile(at: temporary)
            queue.sync { _ = coordinator.pendingImports.remove(name) }
        }
        let staged = try fileStore.stage(source, at: temporary, maximumSize: evictionPolicy.configuration.maximumSize)
        let id: String
        var aliases = Set(keys.filter { !$0.isEmpty })
        if let fileName, let primaryKey {
            // External editors must not change unrelated entries with identical contents.
            let scope = FileCacheFileStore.identifier(for: primaryKey)
            id = FileCacheFileStore.identifier(for: "named:\(scope):\(staged.key):\(fileName)")
        } else {
            id = FileCacheFileStore.identifier(for: staged.key)
            aliases.insert(staged.key)
        }

        return try queue.sync {
            // A business key may refer to an earlier version.
            var existing = try indexStore.entry(identifier: id)
            if let old = existing, !fileStore.isUsableFile(url(old), recordedSize: staged.size) {
                try discard(old)
                existing = nil
            }
            let path = existing?.fileName ?? fileStore.relativePath(identifier: id, fileExtension: fileExtension, fileName: fileName)
            let target = fileStore.fileURL(fileName: path)
            let entry = FileCacheEntry(identifier: id, fileName: path,
                                       size: staged.size, lastAccessTime: now().timeIntervalSince1970)
            if existing == nil {
                try fileStore.install(temporary, at: target)
            }
            do {
                try indexStore.upsert(entry: entry, keys: aliases, category: category)
            } catch {
                if existing == nil { try? fileStore.removeFile(at: target) }
                throw error
            }
            try trimUnlocked(keeping: [id])
            if moveSource, source.resolvingSymlinksInPath() != target.resolvingSymlinksInPath() {
                try fileStore.removeFile(at: source)
            }
            return result(entry)
        }
    }

    public func acquire(for keys: [String]) throws -> FileCacheAccess? {
        try queue.sync { try lookup(keys).map(lease) }
    }

    private func lease(_ entry: FileCacheEntry) -> FileCacheAccess {
        let access = FileCacheAccess(url: url(entry), leaseID: UUID())
        coordinator.fileLeases[access.leaseID] = entry.identifier
        return access
    }

    public func acquireLease(for keys: [String]) throws -> UUID? {
        try acquire(for: keys)?.leaseID
    }

    public func releaseLease(_ leaseID: UUID) throws {
        try queue.sync {
            guard coordinator.fileLeases.removeValue(forKey: leaseID) != nil else { return }
            try trimUnlocked()
        }
    }

    public func storageSummary(category: String? = nil) throws -> FileCacheUsage {
        try queue.sync {
            let memberships = try category == nil ? [:] : indexStore.categories()
            let leased = Set(coordinator.fileLeases.values)
            var usage = FileCacheUsage()
            for entry in try indexStore.entries() {
                let groups = memberships[entry.identifier] ?? []
                if let category, !groups.contains(category) { continue }
                usage.fileCount += 1
                usage.totalSize += entry.size
                if !leased.contains(entry.identifier), category == nil || groups.count == 1 {
                    usage.clearableSize += entry.size
                }
            }
            return usage
        }
    }

    /// Remove expired files first, then the least recently accessed files over budget.
    @discardableResult
    public func trim() throws -> FileCacheClearResult {
        try queue.sync { try trimUnlocked() }
    }

    @discardableResult
    private func trimUnlocked(keeping: Set<String> = []) throws -> FileCacheClearResult {
        let protected = keeping.union(coordinator.fileLeases.values)
        let victims = try evictionPolicy.victims(in: indexStore, protected: protected, at: now())
        return try remove(victims)
    }

    /// A file shared by multiple categories survives until its last category is cleared.
    @discardableResult
    public func clear(category: String? = nil) throws -> FileCacheClearResult {
        try queue.sync { try remove(indexStore.entries(), category: category) }
    }

    /// Remove a file and all its aliases unless it is leased.
    @discardableResult
    public func removeFile(forKey key: String) throws -> FileCacheClearResult {
        try queue.sync {
            guard let entry = try indexStore.entry(forKey: key) else { return FileCacheClearResult() }
            return try remove([entry])
        }
    }

    private func remove(_ entries: [FileCacheEntry], category: String? = nil) throws -> FileCacheClearResult {
        let memberships = try category == nil ? [:] : indexStore.categories()
        let leased = Set(coordinator.fileLeases.values)
        var result = FileCacheClearResult()
        var deleted: [String] = []
        var removalError: Error?
        for entry in entries {
            let groups = memberships[entry.identifier] ?? []
            if let category, !groups.contains(category) { continue }
            if leased.contains(entry.identifier) {
                result.skippedProtectedCount += 1
            } else if let category, groups.count > 1 {
                try indexStore.detach(category, from: entry.identifier)
            } else {
                let size = try? fileStore.fileSize(at: url(entry))
                do {
                    try fileStore.removeFile(at: url(entry))
                } catch {
                    removalError = error
                    continue
                }
                deleted.append(entry.identifier)
                if let size {
                    result.removedFileCount += 1
                    result.freedBytes += size
                }
            }
        }
        try indexStore.remove(identifiers: deleted)
        if let removalError { throw removalError }
        return result
    }

    private func discard(_ entry: FileCacheEntry) throws {
        try fileStore.removeFile(at: url(entry))
        try indexStore.remove(identifiers: [entry.identifier])
    }
}

public final class FileCacheAsync: @unchecked Sendable {
    private weak var cache: FileCache?
    private let queue = DispatchQueue(label: "com.cachekit.file.async", qos: .userInitiated, attributes: .concurrent)

    fileprivate init() {}

    fileprivate func bind(cache: FileCache) {
        self.cache = cache
    }

    public func fileURL(for keys: [String]) async throws -> URL? {
        try await perform { try $0.fileURL(for: keys) }
    }

    public func fileURL(forKey key: String) async throws -> URL? {
        try await perform { try $0.fileURL(forKey: key) }
    }

    @discardableResult
    public func storeFile(at sourceURL: URL, forKey key: String) async throws -> URL {
        try await perform { try $0.storeFile(at: sourceURL, forKey: key) }
    }

    @discardableResult
    public func importFile(
        from sourceURL: URL,
        keys: [String],
        fileExtension: String = "", fileName: String? = nil,
        moveSource: Bool = false, category: String? = nil
    ) async throws -> URL {
        try await perform {
            try $0.importFile(from: sourceURL, keys: keys, fileExtension: fileExtension, fileName: fileName,
                              moveSource: moveSource, category: category)
        }
    }

    public func importAndAcquire(
        from sourceURL: URL, keys: [String], fileExtension: String = "", fileName: String? = nil,
        moveSource: Bool = false, category: String? = nil
    ) async throws -> FileCacheAccess {
        try await perform {
            try $0.importAndAcquire(from: sourceURL, keys: keys, fileExtension: fileExtension, fileName: fileName,
                              moveSource: moveSource, category: category)
        }
    }

    public func acquire(for keys: [String]) async throws -> FileCacheAccess? {
        try await perform { try $0.acquire(for: keys) }
    }

    public func contains(_ keys: [String]) async throws -> Bool {
        try await perform { try $0.contains(keys) }
    }

    public func storageSummary(category: String? = nil) async throws -> FileCacheUsage {
        try await perform { try $0.storageSummary(category: category) }
    }

    @discardableResult
    public func trim() async throws -> FileCacheClearResult {
        try await perform { try $0.trim() }
    }

    @discardableResult
    public func clear(category: String? = nil) async throws -> FileCacheClearResult {
        try await perform { try $0.clear(category: category) }
    }

    @discardableResult
    public func removeFile(forKey key: String) async throws -> FileCacheClearResult {
        try await perform { try $0.removeFile(forKey: key) }
    }

    @discardableResult
    public func bind(keys: [String], toAnyExistingKey existingKeys: [String]) async throws -> URL? {
        try await perform { try $0.bind(keys: keys, toAnyExistingKey: existingKeys) }
    }

    public func acquireLease(for keys: [String]) async throws -> UUID? {
        try await perform { try $0.acquireLease(for: keys) }
    }

    public func releaseLease(_ leaseID: UUID) async throws {
        try await perform { try $0.releaseLease(leaseID) }
    }

    private func perform<Result: Sendable>(
        _ operation: @escaping @Sendable (FileCache) throws -> Result
    ) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [cache] in
                guard let cache else {
                    continuation.resume(throwing: CacheError.deallocated)
                    return
                }
                do {
                    continuation.resume(returning: try operation(cache))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
