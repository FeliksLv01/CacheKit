import Foundation

public struct FileCacheConfiguration: Sendable {
    public let directoryURL: URL
    public let maximumSize: Int64
    public let maximumFileCount: Int

    /// A seconds-based expiration slides on access. Existing caches default to no expiration.
    public let defaultExpiration: CacheExpiration

    public init(
        directoryURL: URL, maximumSize: Int64, maximumFileCount: Int,
        defaultExpiration: CacheExpiration = .never
    ) {
        self.defaultExpiration = defaultExpiration
        precondition(maximumSize > 0)
        precondition(maximumFileCount > 0)
        self.directoryURL = directoryURL
        self.maximumSize = maximumSize
        self.maximumFileCount = maximumFileCount
    }
}

/// Release the lease after the last consumer has finished reading the file.
public struct FileCacheAccess: Sendable {
    public let url: URL
    public let leaseID: UUID
}

public struct FileCacheUsage: Equatable, Sendable {
    public internal(set) var fileCount = 0
    public internal(set) var totalSize: Int64 = 0
    public internal(set) var clearableSize: Int64 = 0
    public var protectedSize: Int64 { totalSize - clearableSize }
}

public struct FileCacheClearResult: Equatable, Sendable {
    public internal(set) var removedFileCount = 0
    public internal(set) var freedBytes: Int64 = 0
    public internal(set) var skippedProtectedCount = 0
}
