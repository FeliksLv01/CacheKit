import Foundation

struct FileCacheLRUEvictionPolicy {
    let configuration: FileCacheConfiguration

    func isExpired(lastAccess: TimeInterval, at now: Date) -> Bool {
        let access = Date(timeIntervalSince1970: lastAccess)
        guard let deadline = configuration.defaultExpiration.expirationDate(relativeTo: access) else { return false }
        return now >= deadline
    }

    private func exceedsLimits(size: Int64, count: Int) -> Bool {
        size > configuration.maximumSize || count > configuration.maximumFileCount
    }

    /// The index supplies entries oldest first, including a tie-breaker for equal timestamps.
    func victims(in index: FileCacheIndexStore, protected: Set<String>, at now: Date) throws -> [FileCacheEntry] {
        guard var usage = try index.totals(),
              exceedsLimits(size: usage.size, count: usage.count) || isExpired(lastAccess: usage.oldest, at: now)
        else { return [] }

        var result: [FileCacheEntry] = []
        // Usually one import only needs one victim, even when the index holds thousands.
        var offset = 0
        while true {
            let page = try index.entries(limit: 64, offset: offset)
            for entry in page {
                guard exceedsLimits(size: usage.size, count: usage.count) || isExpired(lastAccess: entry.lastAccessTime, at: now)
                else { return result }
                guard !protected.contains(entry.identifier) else { continue }
                result.append(entry)
                usage.size -= entry.size
                usage.count -= 1
            }
            guard page.count == 64 else { return result }
            offset += page.count
        }
    }
}
