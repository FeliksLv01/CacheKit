import Darwin
import os.lock

final class UnfairLock: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<os_unfair_lock>

    init() {
        storage = .allocate(capacity: 1)
        storage.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    @inline(__always)
    func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        os_unfair_lock_lock(storage)
        defer { os_unfair_lock_unlock(storage) }
        return try body()
    }
}

final class ReadWriteLock: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<pthread_rwlock_t>

    init() {
        storage = .allocate(capacity: 1)
        storage.initialize(to: pthread_rwlock_t())
        pthread_rwlock_init(storage, nil)
    }

    deinit {
        pthread_rwlock_destroy(storage)
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    @inline(__always)
    func withReadLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        pthread_rwlock_rdlock(storage)
        defer { pthread_rwlock_unlock(storage) }
        return try body()
    }

    @inline(__always)
    func withWriteLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        pthread_rwlock_wrlock(storage)
        defer { pthread_rwlock_unlock(storage) }
        return try body()
    }
}

final class StripedReadWriteLock: @unchecked Sendable {
    static let defaultStripeCount = 64

    private let locks: [ReadWriteLock]

    init(stripeCount: Int = defaultStripeCount) {
        precondition(stripeCount > 0)
        locks = (0 ..< stripeCount).map { _ in ReadWriteLock() }
    }

    @inline(__always)
    func withReadLock<Result>(forKey key: String, _ body: () throws -> Result) rethrows -> Result {
        try locks[lockIndex(forKey: key)].withReadLock(body)
    }

    @inline(__always)
    func withWriteLock<Result>(forKey key: String, _ body: () throws -> Result) rethrows -> Result {
        try locks[lockIndex(forKey: key)].withWriteLock(body)
    }

    func withReadLocks<Result>(forKeys keys: [String], _ body: () throws -> Result) rethrows -> Result {
        try withReadLocks(selectedLocks(forKeys: keys)[...], body)
    }

    func withWriteLocks<Result>(forKeys keys: [String], _ body: () throws -> Result) rethrows -> Result {
        try withWriteLocks(selectedLocks(forKeys: keys)[...], body)
    }

    func withAllWriteLocks<Result>(_ body: () throws -> Result) rethrows -> Result {
        try withWriteLocks(locks[...], body)
    }

    @inline(__always)
    func lockIndex(forKey key: String) -> Int {
        Int(key.hashValue.magnitude % UInt(locks.count))
    }

    private func selectedLocks(forKeys keys: [String]) -> [ReadWriteLock] {
        Set(keys.map(lockIndex(forKey:))).sorted().map { locks[$0] }
    }

    private func withReadLocks<Result>(
        _ locks: ArraySlice<ReadWriteLock>,
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let lock = locks.first else { return try body() }
        return try lock.withReadLock {
            try withReadLocks(locks.dropFirst(), body)
        }
    }

    private func withWriteLocks<Result>(
        _ locks: ArraySlice<ReadWriteLock>,
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let lock = locks.first else { return try body() }
        return try lock.withWriteLock {
            try withWriteLocks(locks.dropFirst(), body)
        }
    }
}
