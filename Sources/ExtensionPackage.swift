import Foundation
import CryptoKit
import Darwin
import ZIPFoundation

/// Keep a reference to the source for review and manual updates. Never keep
/// access to a file provider or save the user's path or URL query parameters.
enum ExtensionSource: Codable, Equatable, Sendable {
    case file(String)
    case signedFile(String)
    case chrome(String)
    case publisher(URL, String)
}

enum ExtensionPackage {
    private enum Problem: LocalizedError {
        case size, unsafe, archive, manifest, theme, download, changed

        var errorDescription: String? {
            switch self {
            case .size: return String(localized: "The extension is too large. Choose a ZIP up to 32 MB with up to 128 MB unpacked and 8,192 items.")
            case .unsafe: return String(localized: "The extension contains unsafe paths, links or duplicate files.")
            case .archive: return String(localized: "Choose a complete, unencrypted ZIP or an extension folder.")
            case .manifest: return String(localized: "This package needs a valid manifest.json at its root or inside one folder.")
            case .theme: return String(localized: "Chrome browser themes are not supported in Search.")
            case .download: return String(localized: "The extension couldn't be downloaded. Check its listing and try again.")
            case .changed: return String(localized: "This download doesn't match the published version. Nothing was installed.")
            }
        }
    }

    private static let fileLimit = 32 * 1024 * 1024
    private static let itemLimit = 8192

    static func inspect(_ directory: URL) async throws -> ExtensionManifest {
        let manifest = try readFile(directory.appendingPathComponent("manifest.json"), limit: 2 * 1024 * 1024)
        return try ExtensionManifest(data: manifest) { locale in
            let file = directory.appendingPathComponent("_locales/\(locale)/messages.json")
            return try? readFile(file, limit: 2 * 1024 * 1024)
        }
    }

    static func stage(file: URL, to destination: URL) async throws -> ExtensionSource {
        guard file.isFileURL else { throw Problem.unsafe }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }

        // Give iCloud and other file providers a chance to materialize the
        // complete package before reading any of its files.
        var error: NSError?
        var result: Result<ExtensionSource, Error> = .failure(Problem.archive)
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &error) { url in
            result = Result {
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isSymbolicLink != true else { throw Problem.unsafe }
                var source = ExtensionSource.file(file.lastPathComponent)
                try stageContents(to: destination) { output in
                    if values.isDirectory == true {
                        try output.copyFolder(url)
                    } else {
                        let data = try readFile(url, limit: fileLimit)
                        if file.pathExtension.lowercased() == "crx" || data.starts(with: "Cr24".utf8) {
                            let package = try Crx.verify(data, expectedID: nil)
                            source = .signedFile(package.id)
                            try output.unpack(package.zip)
                        } else {
                            try output.unpack(data)
                        }
                    }
                }
                return source
            }
        }
        if let error { throw error }
        return try result.get()
    }

    static func stage(storeLink: String, to destination: URL) async throws -> ExtensionSource {
        guard let id = Crx.id(in: storeLink) else { throw Crx.Refused.notAnID }
        return try await stage(source: .chrome(id), to: destination)
    }

    static func stage(source: ExtensionSource, to destination: URL) async throws -> ExtensionSource {
        let zip: Data
        switch source {
        case .file, .signedFile: throw Problem.archive
        case .chrome(let id):
            guard Crx.validID(id) else { throw Crx.Refused.notAnID }
            let url = Crx.downloadURL(for: id)
            let crx: Data
            do {
                crx = try await download(url)
            } catch let first as URLError where first.code == .networkConnectionLost || first.code == .secureConnectionFailed {
                // Retry a transient handshake once in a fresh session. Always
                // leave certificate and hostname validation to the system.
                try await Task.sleep(for: .seconds(1))
                do { crx = try await download(url) }
                catch let second as URLError {
                    throw ExtensionFailure("Couldn’t reach the Chrome Web Store securely (\(second.code.rawValue)). Use Add from Files to import a trusted, signed CRX file.")
                }
            }
            zip = try Crx.verifiedZip(crx, id: id)
        case .publisher(let url, let digest):
            zip = try await download(url)
            let actual = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
            let expected = digest.lowercased()
            guard expected == actual || expected == "sha256:" + actual else { throw Problem.changed }
        }
        try stageContents(to: destination) { try $0.unpack(zip) }
        return source
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        static func allowed(_ url: URL) -> Bool {
            guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
            return ["github.com", "githubusercontent.com", "google.com", "googleusercontent.com", "gvt1.com"]
                .contains { host == $0 || host.hasSuffix("." + $0) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map(Self.allowed) == true ? request : nil)
        }
    }

    private static func download(_ url: URL) async throws -> Data {
        guard Redirects.allowed(url) else { throw Problem.download }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem.download }
        guard response.expectedContentLength <= Int64(fileLimit) else { throw Problem.size }
        var data = Data()
        for try await byte in bytes {
            guard data.count < fileLimit else { throw Problem.size }
            data.append(byte)
        }
        guard !data.isEmpty else { throw Problem.download }
        return data
    }

    /// Write to a private scratch directory. Move one complete, validated
    /// extension into place only after all reads, sizes and checksums pass.
    private static func stageContents(to destination: URL, write: (inout Contents) throws -> Void) throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        var output = Contents(root: scratch)
        try write(&output)
        try Task.checkCancellation()
        var root = scratch
        if !files.fileExists(atPath: scratch.appendingPathComponent("manifest.json").path) {
            let items = try files.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
                .filter { !["__MACOSX", ".DS_Store"].contains($0.lastPathComponent) }
            guard items.count == 1, let wrapper = items.first else { throw Problem.manifest }
            root = wrapper
        }
        guard let data = try? readFile(root.appendingPathComponent("manifest.json"), limit: 2 * 1024 * 1024),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Problem.manifest }
        guard manifest["theme"] == nil else { throw Problem.theme }
        try files.moveItem(at: root, to: destination)
    }

    private static func readFile(_ url: URL, limit: Int) throws -> Data {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw Problem.unsafe }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw Problem.unsafe }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= limit - data.count else { throw Problem.size }
            data.append(chunk)
        }
        return data
    }

    private struct Contents {
        let root: URL
        var paths: Set<String> = []
        var remaining = 128 * 1024 * 1024

        /// Treat ZIP and folder names identically. Never extract links,
        /// permissions or extended attributes from the original package.
        mutating func target(_ path: String, directory: Bool) throws -> URL {
            try Task.checkCancellation()
            guard paths.count < itemLimit, path.utf8.count <= 1024 else { throw Problem.size }
            var name = path[...]
            if name.hasPrefix("./") { name = name.dropFirst(2) }
            if directory && name.hasSuffix("/") { name = name.dropLast() }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard !name.isEmpty, !name.contains("\\"), !name.contains(":"), !name.utf8.contains(0),
                  parts.count <= 32, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  paths.insert(name.lowercased()).inserted else { throw Problem.unsafe }
            let url = root.appendingPathComponent(String(name), isDirectory: directory)
            try FileManager.default.createDirectory(at: directory ? url : url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            return url
        }

        mutating func copyFolder(_ folder: URL, prefix: String = "") throws {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
            let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
            guard items.count <= itemLimit - paths.count else { throw Problem.size }
            for item in items {
                let info = try item.resourceValues(forKeys: keys)
                guard info.isSymbolicLink != true else { throw Problem.unsafe }
                let path = prefix + item.lastPathComponent
                let file = try target(path, directory: info.isDirectory == true)
                if info.isDirectory == true {
                    try copyFolder(item, prefix: path + "/")
                } else {
                    guard info.isRegularFile == true else { throw Problem.unsafe }
                    let data = try readFile(item, limit: min(remaining, fileLimit))
                    remaining -= data.count
                    try data.write(to: file, options: .withoutOverwriting)
                }
            }
        }

        mutating func unpack(_ data: Data) throws {
            // ZIPFoundation's iterator can end early on an unreadable entry.
            // Require the declared number of entries even if the manifest was first.
            let count = try Self.entryCount(data)
            guard let archive = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else { throw Problem.archive }
            var seen = 0
            for entry in archive {
                seen += 1
                guard seen <= count else { throw Problem.archive }
                guard entry.type != .symlink else { throw Problem.unsafe }
                if entry.type == .directory && entry.path == "./" { continue }
                let file = try target(entry.path, directory: entry.type == .directory)
                if entry.type == .directory { continue }
                let limit = min(fileLimit, remaining)
                guard entry.uncompressedSize <= UInt64(limit), entry.compressedSize <= UInt64(data.count) else { throw Problem.size }
                var contents = Data()
                let checksum = try archive.extract(entry) { chunk in
                    try Task.checkCancellation()
                    guard chunk.count <= limit - contents.count else { throw Problem.size }
                    contents.append(chunk)
                }
                guard checksum == entry.checksum, UInt64(contents.count) == entry.uncompressedSize else { throw Problem.archive }
                remaining -= contents.count
                try contents.write(to: file, options: .withoutOverwriting)
            }
            guard seen == count else { throw Problem.archive }
        }

        /// Classic, single-volume ZIP only. The end record may have a comment.
        static func entryCount(_ data: Data) throws -> Int {
            guard data.count >= 22, data.starts(with: [0x50, 0x4b, 3, 4]) else { throw Problem.archive }
            func short(_ offset: Int) -> Int {
                let i = data.startIndex + offset
                return Int(data[i]) | (Int(data[i + 1]) << 8)
            }
            for i in stride(from: data.count - 22, through: max(0, data.count - 22 - 65535), by: -1) {
                guard short(i) == 0x4b50, short(i + 2) == 0x0605, short(i + 20) == data.count - i - 22 else { continue }
                let count = short(i + 10)
                guard short(i + 4) == 0, short(i + 6) == 0, short(i + 8) == count else { throw Problem.archive }
                guard count <= itemLimit else { throw Problem.size }
                return count
            }
            throw Problem.archive
        }
    }
}
