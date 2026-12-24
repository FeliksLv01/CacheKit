import CryptoKit
import Darwin
import Foundation

final class FileCacheFileStore {
    let directoryURL: URL
    private let fileManager: FileManager

    init(directoryURL: URL, fileManager: FileManager) {
        self.directoryURL = directoryURL
        self.fileManager = fileManager
    }

    private var blobs: URL { directoryURL.appendingPathComponent("blobs", isDirectory: true) }
    private var staging: URL { directoryURL.appendingPathComponent("staging", isDirectory: true) }

    func prepare() throws {
        for folder in [blobs, staging] {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }

    func temporaryURL() -> URL {
        staging.appendingPathComponent(UUID().uuidString)
    }

    func fileURL(fileName: String) -> URL {
        blobs.appendingPathComponent(fileName)
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") &&
        name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:")) == nil &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl }
    }

    func relativePath(identifier: String, fileExtension: String, fileName: String?) -> String {
        if let fileName { return "named-\(identifier)/\(fileName)" }
        return self.fileName(identifier: identifier, fileExtension: fileExtension)
    }

    func isValidPath(_ path: String, identifier: String) -> Bool {
        guard identifier.count == 64, identifier.allSatisfy(\.isHexDigit) else { return false }
        if Self.isSafeName(path) { return path == identifier || path.hasPrefix(identifier + ".") }
        let prefix = "named-\(identifier)/"
        return path.hasPrefix(prefix) && Self.isSafeName(String(path.dropFirst(prefix.count)))
    }

    private func isDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        return values?.isDirectory == true && values?.isSymbolicLink == false
    }

    func isUsableFile(_ url: URL, recordedSize: Int64? = nil) -> Bool {
        guard isDirectory(url.deletingLastPathComponent()), isRegularFile(url) else { return false }
        guard let recordedSize else { return true }
        return (try? fileSize(at: url)) == recordedSize
    }

    func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isSymbolicLink == false,
              values.isRegularFile == true else {
            return false
        }
        return true
    }

    func fileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    func contentIdentifier(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try autoreleasepool {
                try handle.read(upToCount: 1024 * 1024)
            }
            guard let data, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "content-sha256:\(digest)"
    }

    func stage(_ source: URL, at temporary: URL, maximumSize: Int64) throws -> (key: String, size: Int64) {
        guard source.isFileURL, isRegularFile(source) else { throw CocoaError(.fileReadNoSuchFile) }
        guard try fileSize(at: source) <= maximumSize else { throw CocoaError(.fileWriteOutOfSpace) }
        try fileManager.copyItem(at: source, to: temporary)
        let size = try fileSize(at: temporary)
        guard size <= maximumSize else { throw CocoaError(.fileWriteOutOfSpace) }
        return try (contentIdentifier(at: temporary), size)
    }

    func install(_ temporary: URL, at destination: URL) throws {
        let folder = destination.deletingLastPathComponent()
        if folder != blobs {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            guard isDirectory(folder) else { throw CocoaError(.fileWriteNoPermission) }
        }
        try fileManager.moveItem(at: temporary, to: destination)
    }

    func removeFile(at url: URL) throws {
        let parent = url.deletingLastPathComponent()
        guard isDirectory(parent) else { return }
        defer {
            // Never recursively remove siblings created by an external application.
            if parent.lastPathComponent.hasPrefix("named-"), parent.deletingLastPathComponent().path == blobs.path {
                _ = rmdir(parent.path)
            }
        }
        do {
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try fileManager.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    func removeOrphanedFiles(retaining files: Set<String>, imports: Set<String>) throws {
        // Skip live named directories entirely, including any editor sidecars.
        let retained = Set(files.map { String($0.prefix { $0 != "/" }) })
        for (directory, names) in [(blobs, retained), (staging, imports)] {
            let contents = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
            for url in contents where !names.contains(url.lastPathComponent) {
                let name = url.lastPathComponent
                if isRegularFile(url) {
                    try removeFile(at: url)
                } else if directory == blobs, name.hasPrefix("named-"), name.count == 70,
                          name.dropFirst(6).allSatisfy(\.isHexDigit), isDirectory(url) {
                    let children = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                    for child in children where isRegularFile(child) {
                        try removeFile(at: child)
                    }
                    _ = rmdir(url.path)
                }
            }
        }
    }

    static func identifier(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileName(identifier: String, fileExtension: String) -> String {
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let normalizedExtension = String(
            fileExtension
                .lowercased()
                .unicodeScalars
                .filter { allowedCharacters.contains($0) }
                .prefix(32)
        )
        return normalizedExtension.isEmpty ? identifier : "\(identifier).\(normalizedExtension)"
    }
}
