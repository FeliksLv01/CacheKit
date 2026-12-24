import CryptoKit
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

    func destinationURL(identifier: String, fileExtension: String) -> URL {
        fileURL(fileName: fileName(identifier: identifier, fileExtension: fileExtension))
    }

    func isUsableFile(_ url: URL, recordedSize: Int64? = nil) -> Bool {
        guard isRegularFile(url) else { return false }
        guard let recordedSize else { return true }
        return (try? fileSize(at: url)) == recordedSize
    }

    func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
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
        try fileManager.moveItem(at: temporary, to: destination)
    }

    func removeFile(at url: URL) throws {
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
        for (directory, names) in [(blobs, files), (staging, imports)] {
            let contents = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
            for url in contents where !names.contains(url.lastPathComponent) && isRegularFile(url) {
                try removeFile(at: url)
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
