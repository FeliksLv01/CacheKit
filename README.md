# CacheKit

CacheKit is a Swift 6-native cache library for iOS and macOS. It provides memory, disk, hybrid,
and content-addressed file caches with synchronous and Swift Concurrency APIs.

The core cache deliberately uses a proven architecture: an in-memory LRU backed by
SQLite metadata and external files for large values. CacheKit does not introduce a new
cache algorithm. Its focus is a type-safe Swift API, explicit codecs, predictable
concurrency, transactional batch operations, and a dedicated file cache.

## Requirements

- iOS 15.0+ or macOS 12.0+
- Swift 6.0+
- Xcode 16.0+

## Installation

The file cache APIs below are on the `fix/file-cache-lru` branch. The published
0.1.2 release predates these changes. For local development, use
`.package(path: "../CacheKit")` with this branch checked out.

### Swift Package Manager

Add the package URL in Xcode, or add it to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/FeliksLv01/CacheKit.git", branch: "fix/file-cache-lru")
]
```

Then add `CacheKit` to the target dependencies.

### CocoaPods

```ruby
pod 'CacheKit',
    git: 'https://github.com/FeliksLv01/CacheKit.git',
    branch: 'fix/file-cache-lru'
```

The runtime library has no third-party dependencies. It links the system SQLite library.
`Cache` and `YYCache` are used by the benchmark target only and are not exposed to clients.

## Usage

```swift
import CacheKit

let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
let configuration = CacheConfiguration(
    name: "documents",
    directoryURL: root,
    storageMode: .hybrid
)
let cache = try CacheKit.Cache<Data>(configuration: configuration, codec: .data)

try cache.setValue(Data("hello".utf8), forKey: "greeting")
let value = try cache.value(forKey: "greeting")

let loaded = try await cache.async.value(forKey: "profile", orLoad: {
    try await downloadProfile()
})
```

`CacheCodec.codable` provides JSON encoding for `Codable` values. Custom codecs can
be supplied for other formats.

### File cache

```swift
let fileCache = try FileCache(configuration: FileCacheConfiguration(
    directoryURL: root.appendingPathComponent("files"),
    maximumSize: 2 * 1024 * 1024 * 1024,
    maximumFileCount: 5_000,
    defaultExpiration: .seconds(30 * 86400)
))

let key = "document-123"
let access = try await fileCache.async.importAndAcquire(
    from: downloadedURL, keys: [key], fileExtension: "pdf",
    moveSource: true, category: "downloads"
)
// Keep the lease until the consumer has finished reading access.url.
try await fileCache.async.releaseLease(access.leaseID)

let usage = try await fileCache.async.storageSummary(category: "downloads")
let cleared = try await fileCache.async.clear(category: "downloads")
```

Pass `fileName: "Report.pdf"` instead of `fileExtension:` to either import
method when another app needs the original name. Named entries are isolated
by the first nonempty key, content and filename. They have the same size,
expiration and lease rules as other entries. Supply a single safe filename
(up to 255 UTF-8 bytes). The name is visible on disk and in the index.
The entire cache directory is disposable, including named subdirectories.
Do not use it to store permanent edits or unrelated documents.

Use one dedicated directory per cache. It contains `files.sqlite`, `blobs/` and
`staging/`. The old flat layout is not migrated. Initialization performs file
I/O and should run off the main thread. Use stable keys, avoiding signed URLs.
Lookup tries keys in order. Only imports and explicit `bind` calls assign aliases.
`contains` checks availability without refreshing access time. `acquire(for:)`
returns a URL and a lease together. A lease protects the file from both manual
and automatic removal within the current process.

Opening a cache, importing a file and releasing a lease enforce expiration and
LRU limits. Schedule `trim()` for idle periods if needed. Expiration defaults to
`.never`. A seconds-based limit slides on access. A single oversized file is
rejected before moving the source. Active leases can temporarily exceed limits.
Clearing one category retains files used by other categories. `removeFile(forKey:)`
removes the underlying file and all its aliases unless leased.

## Design

- `Cache<Value>` is a modern Swift implementation of the established memory-LRU plus
  SQLite-backed disk-cache design used by mature iOS cache libraries.
- Memory LRU uses `os_unfair_lock`, a Swift dictionary, and a doubly linked list.
- Disk metadata uses SQLite WAL through CacheKit's focused internal SQLite layer.
- Disk values support size, count, and expiration limits.
- Large values are stored externally while small values remain inline in SQLite.
- Batch reads use a consistent snapshot; batch writes and removals use one transaction.
- Concurrent loads for the same key are coalesced into a single operation.
- Multiple cache instances for the same directory coordinate file lifecycle safely.
- `FileCache` adds content-addressed storage, SHA-256 deduplication, aliases, and
  leases that protect files from eviction while they are in use.

## Example and benchmarks

The Example project is generated by XcodeGen and includes both the library tests and
comparative benchmarks against Cache 6.0.0 and YYCache 1.0.4.

```bash
brew install xcodegen
bundle install
cd Example
./generate_project.sh
bundle exec pod install
xcodebuild -workspace CacheKitExample.xcworkspace \
  -scheme CacheKitExample \
  -configuration Release \
  -destination 'platform=iOS,id=YOUR_DEVICE_UDID' \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID \
  CODE_SIGN_STYLE=Automatic \
  test | xcbeautify
```

The project, app target, library tests, benchmark tests, shared scheme, and Release test
configuration all come from `project.yml`.

### Existing baseline

The following measurements are from a Release build running arm64 on a physical iPhone 12
(`iPhone13,2`) with iOS 26.5.2 and Xcode 26.6. Memory tests perform 100,000 operations
with 256-byte values. Disk tests perform 1,000 operations with 1 KB inline values. Memory
keys are pre-generated before measurement and use the same input set for every compared
implementation.

| Scenario | CacheKit | YYCache 1.0.4 | Cache 6.0.0 |
| --- | ---: | ---: | ---: |
| Memory read | 0.030s | 0.032s | 0.055s |
| Memory write | 0.062s | 0.075s | 0.127s |
| Disk read | 0.014s | 0.023s | 0.185s |
| Disk write | 0.087s | 0.069s | 0.951s |
| Concurrent disk read | 0.032s | 0.098s | 0.322s |
| Concurrent mixed read/write | 0.070s | 0.095s | 0.415s |

| CacheKit scenario | Time |
| --- | ---: |
| Batch disk read | 0.010s |
| Batch disk write | 0.017s |
| Concurrent external disk read | 0.074s |

These numbers are regression baselines, not guarantees. Re-run them on representative
devices and workloads before making performance decisions.

## Development

Run `swift test` on macOS. For iOS use the simulator:

```bash
xcodebuild test \
  -scheme CacheKit \
  -destination 'platform=iOS Simulator,name=iPhone 17' | xcbeautify
```

## License

CacheKit is available under the MIT License. See [LICENSE](LICENSE).
