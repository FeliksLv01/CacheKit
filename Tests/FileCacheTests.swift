import XCTest
@testable import CacheKit

final class FileCacheTests: XCTestCase {
    func testNamedFilesKeepTheirNamesAndAreIsolatedAcrossKeys() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 4)
        let source = try fixture.makeFile(name: "input", contents: "abc")
        let name = "Summary #1 会议.pdf"
        let access = try await fixture.cache.async.importAndAcquire(from: source, keys: ["one"], fileName: name)
        let other = try await fixture.cache.async.importFile(from: source, keys: ["two"], fileName: name)
        XCTAssertEqual(access.url.lastPathComponent, name)
        XCTAssertEqual(other.lastPathComponent, name)
        XCTAssertNotEqual(access.url, other)
        try Data("xyz".utf8).write(to: access.url)
        XCTAssertEqual(try Data(contentsOf: other), Data("abc".utf8))
        let reopened = try fixture.makeCache()
        XCTAssertEqual(try reopened.fileURL(forKey: "one"), access.url)
        XCTAssertEqual(try reopened.storageSummary().totalSize, 6)
        XCTAssertEqual(try reopened.clear().skippedProtectedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.deletingLastPathComponent().path))
        try await fixture.cache.async.releaseLease(access.leaseID)
        XCTAssertEqual(try reopened.clear().freedBytes, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: access.url.deletingLastPathComponent().path))
    }

    func testNamedFileEvictionAndInvalidNames() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 1)
        let source = try fixture.makeFile(name: "input", contents: "abc")
        for name in ["", ".", "..", ".hidden", "../outside", "a/\u{301}b", "a\\b", "a:b", "a\u{202e}b", "a\0b", String(repeating: "x", count: 256)] {
            XCTAssertThrowsError(try fixture.cache.importFile(from: source, keys: ["one"], fileName: name, moveSource: true))
        }
        let first = try fixture.cache.importFile(from: source, keys: ["one"], fileName: "one.txt")
        let next = try fixture.cache.importFile(from: source, keys: ["two"], fileName: "two.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try fixture.cache.fileURL(forKey: "two"), next)
    }

    func testNamedFileDoesNotFollowReplacedDirectory() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 1)
        let source = try fixture.makeFile(name: "input", contents: "abc")
        let target = try fixture.cache.importFile(from: source, keys: ["one"], fileName: "input")
        let folder = target.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: fixture.rootURL)
        XCTAssertNil(try fixture.cache.fileURL(forKey: "one"))
        XCTAssertThrowsError(try fixture.cache.importFile(from: source, keys: ["one"], fileName: "input"))
        XCTAssertEqual(try Data(contentsOf: source), Data("abc".utf8))
    }

    func testReplacementDoesNotDiscardNewDownloadOrChangeOtherAliases() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let first = try fixture.makeFile(name: "v1", contents: "one")
        let original = try fixture.cache.importFile(from: first, keys: ["document", "backup"], fileExtension: "txt")
        let second = try fixture.makeFile(name: "v2", contents: "two")
        let updated = try fixture.cache.storeFile(at: second, forKey: "document")
        XCTAssertEqual(try Data(contentsOf: updated), Data("two".utf8))
        XCTAssertNotEqual(original, updated)
        XCTAssertEqual(try fixture.cache.fileURL(forKey: "backup"), original)
    }

    func testLookupUsesCallerOrderAndNeverBindsFallbackKeys() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let a = try fixture.cache.storeFile(at: fixture.makeFile(name: "a", contents: "a"), forKey: "a")
        let b = try fixture.cache.storeFile(at: fixture.makeFile(name: "b", contents: "b"), forKey: "b")
        XCTAssertEqual(try fixture.cache.fileURL(for: ["unknown", "b", "a"]), b)
        XCTAssertNil(try fixture.cache.fileURL(forKey: "unknown"))
        XCTAssertEqual(try fixture.cache.fileURL(forKey: "a"), a)
        try FileManager.default.removeItem(at: a)
        XCTAssertEqual(try fixture.cache.fileURL(for: ["a", "b"]), b)
    }

    func testOversizedDownloadRemainsAtSource() throws {
        let fixture = try Fixture(maximumSize: 2, maximumFileCount: 1)
        let file = try fixture.makeFile(name: "large", contents: "abc")
        XCTAssertThrowsError(try fixture.cache.storeFile(at: file, forKey: "large"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(try fixture.cache.fileURL(forKey: "large"))
    }

    func testEqualTimeLRUAndByteLimitFollowActualAccessOrder() throws {
        let fixture = try Fixture(maximumSize: 4, maximumFileCount: 10, now: { Date(timeIntervalSince1970: 1) })
        for id in ["a", "b"] {
            try fixture.cache.storeFile(at: fixture.makeFile(name: id, contents: id + id), forKey: id)
        }
        let lease = try XCTUnwrap(fixture.cache.acquire(for: ["a"]))
        try fixture.cache.releaseLease(lease.leaseID)
        XCTAssertTrue(try fixture.cache.contains(["b"]))
        try fixture.cache.storeFile(at: fixture.makeFile(name: "c", contents: "cc"), forKey: "c")
        XCTAssertFalse(try fixture.cache.contains(["b"]))
        XCTAssertTrue(try fixture.cache.contains(["a"]))
        XCTAssertEqual(try fixture.cache.storageSummary().totalSize, 4)
    }

    func testTrimSpansMultiplePagesAndKeepsLeasedFiles() throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1))
        let fixture = try Fixture(maximumSize: 1024, maximumFileCount: 100, expiration: .seconds(10), now: { clock.now() })
        for index in 0 ..< 67 {
            let source = try fixture.makeFile(name: "source", contents: String(index))
            try fixture.cache.storeFile(at: source, forKey: String(index))
        }
        let access = try XCTUnwrap(fixture.cache.acquire(for: ["0"]))
        clock.advance(by: 10)
        XCTAssertEqual(try fixture.cache.trim().removedFileCount, 66)
        XCTAssertEqual(try fixture.cache.storageSummary().protectedSize, 1)
        try fixture.cache.releaseLease(access.leaseID)
        XCTAssertEqual(try fixture.cache.storageSummary().fileCount, 0)
    }

    func testSlidingExpirationAndNonRefreshingProbe() throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1))
        let fixture = try Fixture(maximumSize: 50, maximumFileCount: 5, expiration: .seconds(10), now: { clock.now() })
        try fixture.cache.storeFile(at: fixture.makeFile(name: "a", contents: "old"), forKey: "a")
        try fixture.cache.storeFile(at: fixture.makeFile(name: "b", contents: "new"), forKey: "b")
        clock.advance(by: 9)
        XCTAssertTrue(try fixture.cache.contains(["a"]))
        let b = try fixture.cache.fileURL(forKey: "b")
        clock.advance(by: 1)
        XCTAssertEqual(try fixture.cache.fileURL(for: ["a", "b"]), b)
        XCTAssertFalse(try fixture.cache.contains(["a"]))
        clock.advance(by: 10)
        XCTAssertEqual(try fixture.cache.trim().freedBytes, 3)
        XCTAssertEqual(try fixture.cache.storageSummary().fileCount, 0)
    }

    func testLeasesSurviveConcurrentClearAndReopenUntilLastRelease() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1))
        let fixture = try Fixture(maximumSize: 10, maximumFileCount: 1, expiration: .seconds(5), now: { clock.now() })
        let first = try await fixture.cache.async.importAndAcquire(from: fixture.makeFile(name: "a", contents: "doc"),
                                                                  keys: ["a"], fileExtension: "pdf")
        let second = try XCTUnwrap(fixture.cache.acquire(for: ["a"]))
        clock.advance(by: 5)
        let other = try fixture.makeCache()
        XCTAssertEqual(try other.clear().skippedProtectedCount, 1)
        try await fixture.cache.async.releaseLease(first.leaseID)
        XCTAssertEqual(try other.storageSummary().protectedSize, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        try fixture.cache.releaseLease(second.leaseID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertEqual(try other.storageSummary().fileCount, 0)
    }

    func testSharedContentAndCategoryAccounting() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let file = try fixture.makeFile(name: "a", contents: "doc")
        for group in ["one", "two"] {
            try fixture.cache.importFile(from: file, keys: [group], fileExtension: "pdf", category: group)
        }
        let metadata = try fixture.cache.storageSummary()
        XCTAssertEqual(metadata.totalSize, 3)
        XCTAssertEqual(metadata.clearableSize, 3)
        XCTAssertEqual(try fixture.cache.storageSummary(category: "one").clearableSize, 0)
        XCTAssertEqual(try fixture.cache.clear(category: "one").freedBytes, 0)
        XCTAssertEqual(try fixture.cache.storageSummary(category: "one").fileCount, 0)
        XCTAssertTrue(try fixture.cache.contains(["two"]))
        XCTAssertEqual(try fixture.cache.clear(category: "two").freedBytes, 3)
        XCTAssertFalse(try fixture.cache.contains(["one", "two"]))
    }

    func testInterruptedImportAndExpiredFileAreCleanedOnOpen() throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1))
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10, expiration: .seconds(1), now: { clock.now() })
        let file = try fixture.cache.storeFile(at: fixture.makeFile(name: "a", contents: "a"), forKey: "a")
        let root = fixture.configuration.directoryURL
        let marker = root.appendingPathComponent("keep")
        let staging = root.appendingPathComponent("staging/partial")
        let orphan = root.appendingPathComponent("blobs/orphan")
        for url in [marker, staging, orphan] { try Data("x".utf8).write(to: url) }
        clock.advance(by: 1)
        XCTAssertEqual(try fixture.makeCache().storageSummary().fileCount, 0)
        for url in [file, staging, orphan] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testFailedIndexCommitRetainsSourceAndRollsBackFile() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let root = fixture.configuration.directoryURL
        let db = try SQLiteDatabase(path: root.appendingPathComponent("files.sqlite").path, configuration: SQLiteConfiguration())
        try db.execute(sql: "CREATE TRIGGER fail BEFORE INSERT ON cache_alias BEGIN SELECT RAISE(ABORT, 'failed'); END")
        let source = try fixture.makeFile(name: "doc", contents: "new")
        XCTAssertThrowsError(try fixture.cache.storeFile(at: source, forKey: "doc"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try fixture.cache.storageSummary().fileCount, 0)
        for dir in ["blobs", "staging"] {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path).isEmpty)
        }
    }

    func testConcurrentImportsAndClearCannotInvalidateActiveURLs() async throws {
        let fixture = try Fixture(maximumSize: 8, maximumFileCount: 1)
        let source = try fixture.makeFile(name: "source", contents: "payload")
        let cache = fixture.cache
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0 ..< 16 {
                group.addTask {
                    let access = try await cache.async.importAndAcquire(from: source, keys: [String(i)], fileExtension: "txt")
                    try await cache.async.clear()
                    XCTAssertEqual(try Data(contentsOf: access.url), Data("payload".utf8))
                    try await cache.async.releaseLease(access.leaseID)
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(try cache.clear().freedBytes, 7)
    }

    func testAliasesResolveSameImportedFile() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let sourceURL = try fixture.makeFile(name: "source.txt", contents: "hello")
        let cachedURL = try await fixture.cache.async.storeFile(at: sourceURL, forKey: "local")

        let boundURL = try await fixture.cache.async.bind(
            keys: ["server", "https://cdn.example.com/file"],
            toAnyExistingKey: ["local"]
        )

        XCTAssertEqual(boundURL, cachedURL)
        let serverURL = try await fixture.cache.async.fileURL(forKey: "server")
        let remoteURL = try await fixture.cache.async.fileURL(forKey: "https://cdn.example.com/file")
        XCTAssertEqual(serverURL, cachedURL)
        XCTAssertEqual(remoteURL, cachedURL)
    }

    func testLeastRecentlyUsedFileIsEvicted() async throws {
        let clock = TestClock(date: Date(timeIntervalSince1970: 1))
        let fixture = try Fixture(maximumSize: 10, maximumFileCount: 2, now: { clock.now() })

        for index in 1 ... 2 {
            let sourceURL = try fixture.makeFile(name: "\(index).txt", contents: "\(index)")
            _ = try await fixture.cache.async.storeFile(at: sourceURL, forKey: "\(index)")
            clock.advance(by: 1)
        }
        _ = try await fixture.cache.async.fileURL(forKey: "1")
        clock.advance(by: 1)
        let sourceURL = try fixture.makeFile(name: "3.txt", contents: "3")
        _ = try await fixture.cache.async.storeFile(at: sourceURL, forKey: "3")

        let firstURL = try await fixture.cache.async.fileURL(forKey: "1")
        let secondURL = try await fixture.cache.async.fileURL(forKey: "2")
        let thirdURL = try await fixture.cache.async.fileURL(forKey: "3")
        XCTAssertNotNil(firstURL)
        XCTAssertNil(secondURL)
        XCTAssertNotNil(thirdURL)
    }

    func testIndexSurvivesCacheRecreation() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let sourceURL = try fixture.makeFile(name: "source.pdf", contents: "pdf")
        let cachedURL = try await fixture.cache.async.storeFile(at: sourceURL, forKey: "persisted")

        let restoredCache = try fixture.makeCache()
        let restoredURL = try await restoredCache.async.fileURL(forKey: "persisted")
        XCTAssertEqual(restoredURL, cachedURL)
    }

    func testLeasedFileIsNotEvictedUntilLeaseIsReleased() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 1)
        let firstSourceURL = try fixture.makeFile(name: "first.txt", contents: "first")
        let firstURL = try await fixture.cache.async.storeFile(at: firstSourceURL, forKey: "first")
        let leaseID = try await fixture.cache.async.acquireLease(for: ["first"])

        let secondSourceURL = try fixture.makeFile(name: "second.txt", contents: "second")
        _ = try await fixture.cache.async.storeFile(at: secondSourceURL, forKey: "second")

        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        guard let leaseID else { return XCTFail("Expected lease") }
        try await fixture.cache.async.releaseLease(leaseID)
        let releasedURL = try await fixture.cache.async.fileURL(forKey: "first")
        XCTAssertNil(releasedURL)
    }

    func testURLKeyFilterDefaultsToAbsoluteStringAndSupportsCustomization() {
        guard let url = URL(string: "https://cdn.example.com/file.pdf?token=one") else {
            return XCTFail("Expected URL")
        }
        XCTAssertEqual(FileCacheKeyFilter.absoluteString.cacheKey(for: url), url.absoluteString)

        let filter = FileCacheKeyFilter { url in
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.query = nil
            return components?.url?.absoluteString
        }
        XCTAssertEqual(filter.cacheKey(for: url), "https://cdn.example.com/file.pdf")
    }

    func testSameContentIsStoredOnceOutsideOfStaging() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let firstSourceURL = try fixture.makeFile(name: "first.txt", contents: "same")
        let secondSourceURL = try fixture.makeFile(name: "second.txt", contents: "same")

        let firstURL = try await fixture.cache.async.storeFile(at: firstSourceURL, forKey: "first")
        let secondURL = try await fixture.cache.async.storeFile(at: secondSourceURL, forKey: "second")

        XCTAssertEqual(firstURL, secondURL)
        let files = try FileManager.default.contentsOfDirectory(atPath: firstURL.deletingLastPathComponent().path)
        XCTAssertEqual(files, [firstURL.lastPathComponent])
        let staging = fixture.configuration.directoryURL.appendingPathComponent("staging")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    func testSynchronousAPIStoresAndReadsFile() throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let sourceURL = try fixture.makeFile(name: "sync.txt", contents: "sync")
        let importedURL = try fixture.cache.storeFile(at: sourceURL, forKey: "sync")

        XCTAssertEqual(try fixture.cache.fileURL(forKey: "sync"), importedURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    func testStoreFileMovesDownloadedFileIntoCacheDirectory() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let downloadedURL = try fixture.makeFile(name: "downloaded.pdf", contents: "downloaded")

        let cachedURL = try await fixture.cache.async.storeFile(
            at: downloadedURL,
            forKey: "https://cdn.example.com/file"
        )

        XCTAssertEqual(cachedURL.deletingLastPathComponent().path, fixture.configuration.directoryURL.appendingPathComponent("blobs").path)
        XCTAssertEqual(cachedURL.pathExtension, "pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedURL.path))
        let resolvedURL = try await fixture.cache.async.fileURL(forKey: "https://cdn.example.com/file")
        XCTAssertEqual(resolvedURL, cachedURL)
    }

    func testFileWithSizeDifferentFromIndexIsRemoved() async throws {
        let fixture = try Fixture(maximumSize: 100, maximumFileCount: 10)
        let sourceURL = try fixture.makeFile(name: "source.txt", contents: "original")
        let cachedURL = try await fixture.cache.async.storeFile(at: sourceURL, forKey: "file")
        try Data("changed-size".utf8).write(to: cachedURL)

        let resolvedURL = try await fixture.cache.async.fileURL(forKey: "file")

        XCTAssertNil(resolvedURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedURL.path))
    }

}

private final class Fixture {
    let rootURL: URL
    let configuration: FileCacheConfiguration
    let now: @Sendable () -> Date
    let cache: FileCache

    init(
        maximumSize: Int64,
        maximumFileCount: Int,
        expiration: CacheExpiration = .never,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        configuration = FileCacheConfiguration(
            directoryURL: rootURL.appendingPathComponent("cache"),
            maximumSize: maximumSize,
            maximumFileCount: maximumFileCount,
            defaultExpiration: expiration
        )
        self.now = now
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        cache = try FileCache(configuration: configuration, now: now)
    }

    deinit {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func makeCache() throws -> FileCache {
        try FileCache(configuration: configuration, now: now)
    }

    func makeFile(name: String, contents: String) throws -> URL {
        let url = rootURL.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }
}
