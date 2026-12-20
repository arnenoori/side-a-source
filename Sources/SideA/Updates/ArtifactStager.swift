import CryptoKit
import Foundation
import os
import SideACore

/// Conditional ETag signed-feed client and resumable content-addressed artifact stager.
actor ArtifactStager {
    enum FeedResult: Sendable {
        case notModified
        case verified(SignedAppcast, etag: String?)
        case invalidSignature(SignedAppcast.ParseError)
        case networkError(String)
    }

    enum StageError: Error, LocalizedError, Sendable {
        case badStatus(Int)
        case verificationFailed(SparkleSignature.Failure)
        case ioFailed(String)

        var errorDescription: String? {
            switch self {
            case .badStatus(let code): return "Update server returned HTTP \(code)."
            case .verificationFailed(let reason): return "Downloaded update failed Ed25519 verification (\(reason))."
            case .ioFailed(let message): return message
            }
        }
    }

    struct CacheIndexEntry: Codable, Equatable, Sendable {
        let build: String
        let url: String
        let edSignature: String
        let sha256: String
        let length: UInt64
        let storedAt: Double
    }

    private let logger = Logger(subsystem: "com.arnenoori.sidea", category: "updates")
    let root: URL
    private let session: URLSession
    private var lastETag: String?
    private var lastVerifiedAppcast: SignedAppcast?

    var cacheDirectory: URL { root.appendingPathComponent("cache", isDirectory: true) }
    var stagingDirectory: URL { root.appendingPathComponent("staging", isDirectory: true) }
    var indexURL: URL { cacheDirectory.appendingPathComponent("index.json") }
    var cachedAppcastURL: URL { cacheDirectory.appendingPathComponent("appcast.xml") }

    init(root: URL, session: URLSession? = nil) {
        self.root = root
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 300
            config.urlCache = nil
            config.httpCookieStorage = nil
            self.session = URLSession(configuration: config)
        }
    }

    func cachedSignedAppcast() -> SignedAppcast? { lastVerifiedAppcast }

    func cachedFileURL(sha256: String) -> URL {
        cacheDirectory.appendingPathComponent(sha256)
    }

    /// Fetches `feedURL` with `If-None-Match` and verifies Sparkle's Ed25519 signature before parsing.
    func fetchSignedFeed(url: URL, publicKeyBase64: String, forceFresh: Bool = false) async -> FeedResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("SideA-Updater/2", forHTTPHeaderField: "User-Agent")
        if !forceFresh, let etag = lastETag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .networkError("Non-HTTP response from update feed.")
            }
            if http.statusCode == 304 {
                return .notModified
            }
            guard http.statusCode == 200 else {
                return .networkError("Update feed returned HTTP \(http.statusCode).")
            }
            do {
                let parsed = try SignedAppcast.verifyAndParse(data, publicKeyBase64: publicKeyBase64)
                let newETag = http.value(forHTTPHeaderField: "ETag")
                lastETag = newETag
                lastVerifiedAppcast = parsed
                saveSignedAppcastCopy(data)
                return .verified(parsed, etag: newETag)
            } catch {
                logger.error("Rejected update feed with invalid Ed25519 signature: \(String(describing: error), privacy: .public)")
                return .invalidSignature(error)
            }
        } catch {
            return .networkError(error.localizedDescription)
        }
    }

    /// Returns an already-verified cached artifact if present on disk and intact (zero network bytes).
    func lookupCached(item: SignedAppcastItem, payload: UpdatePayload, publicKeyBase64: String) -> CachedUpdateArtifact? {
        let entries = loadIndex()
        guard let entry = entries.first(where: {
            $0.build == item.build && $0.url == payload.url.absoluteString && $0.edSignature == payload.edSignature
        }) else { return nil }
        let fileURL = cachedFileURL(sha256: entry.sha256)
        guard let data = try? Data(contentsOf: fileURL),
              UInt64(data.count) == payload.length,
              Self.sha256Hex(data) == entry.sha256,
              (try? SparkleSignature.verifyArtifact(data, expectedLength: payload.length, signatureBase64: payload.edSignature, publicKeyBase64: publicKeyBase64)) != nil else {
            try? FileManager.default.removeItem(at: fileURL)
            removeIndexEntry(sha256: entry.sha256)
            return nil
        }
        return CachedUpdateArtifact(
            build: item.build,
            version: item.version,
            sha256: entry.sha256,
            payload: payload,
            isCritical: item.isCritical,
            releaseNotes: item.releaseNotes
        )
    }

    /// Downloads `payload` using resumable HTTP Range requests, verifies its Ed25519 signature and exact length,
    /// and promotes it atomically into the content-addressed cache.
    func downloadAndVerify(
        item: SignedAppcastItem,
        payload: UpdatePayload,
        publicKeyBase64: String
    ) async throws -> CachedUpdateArtifact {
        if let hit = lookupCached(item: item, payload: payload, publicKeyBase64: publicKeyBase64) {
            return hit
        }
        let fm = FileManager.default
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let keyHash = Self.sha256Hex(Data(payload.url.absoluteString.utf8)).prefix(16)
        let partURL = stagingDirectory.appendingPathComponent("\(item.build)-\(keyHash).part")
        let etagURL = stagingDirectory.appendingPathComponent("\(item.build)-\(keyHash).etag")

        try await fetchResumable(from: payload.url, to: partURL, etagURL: etagURL, expectedLength: payload.length)

        let bytes: Data
        do {
            bytes = try Data(contentsOf: partURL)
        } catch {
            throw StageError.ioFailed(error.localizedDescription)
        }

        do {
            try SparkleSignature.verifyArtifact(
                bytes,
                expectedLength: payload.length,
                signatureBase64: payload.edSignature,
                publicKeyBase64: publicKeyBase64
            )
        } catch {
            // Quarantine/purge corrupt staged bytes immediately so retries start clean.
            try? fm.removeItem(at: partURL)
            try? fm.removeItem(at: etagURL)
            throw StageError.verificationFailed(error)
        }

        let digest = Self.sha256Hex(bytes)
        let finalURL = cachedFileURL(sha256: digest)
        if fm.fileExists(atPath: finalURL.path) {
            try? fm.removeItem(at: partURL)
        } else {
            try fm.moveItem(at: partURL, to: finalURL)
        }
        try? fm.removeItem(at: etagURL)

        var entries = loadIndex().filter { $0.sha256 != digest }
        entries.append(CacheIndexEntry(
            build: item.build,
            url: payload.url.absoluteString,
            edSignature: payload.edSignature,
            sha256: digest,
            length: payload.length,
            storedAt: Date().timeIntervalSince1970
        ))
        saveIndex(entries)

        return CachedUpdateArtifact(
            build: item.build,
            version: item.version,
            sha256: digest,
            payload: payload,
            isCritical: item.isCritical,
            releaseNotes: item.releaseNotes
        )
    }

    /// Evicts any staged partial files and cached artifacts belonging to a superseded `build`.
    func evict(build: String) {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent.hasPrefix("\(build)-") {
                try? fm.removeItem(at: file)
            }
        }
        var entries = loadIndex()
        let dropped = entries.filter { $0.build == build }
        entries.removeAll { $0.build == build }
        for entry in dropped {
            try? fm.removeItem(at: cachedFileURL(sha256: entry.sha256))
        }
        saveIndex(entries)
    }

    /// Keeps only cached artifacts matching `keepBuild` (or clears all if nil).
    func pruneCache(keepingBuild keepBuild: String?) {
        let fm = FileManager.default
        let entries = loadIndex()
        let kept = entries.filter { $0.build == keepBuild }
        let keptHashes = Set(kept.map(\.sha256))
        if let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) {
            for file in files {
                let name = file.lastPathComponent
                if name == "index.json" || name == "appcast.xml" || keptHashes.contains(name) { continue }
                try? fm.removeItem(at: file)
            }
        }
        saveIndex(kept)
    }

    private func fetchResumable(from url: URL, to partURL: URL, etagURL: URL, expectedLength: UInt64) async throws {
        let fm = FileManager.default
        let existingSize: UInt64 = {
            guard let attrs = try? fm.attributesOfItem(atPath: partURL.path),
                  let size = attrs[.size] as? NSNumber else { return 0 }
            let count = size.uint64Value
            if count > expectedLength {
                try? fm.removeItem(at: partURL)
                return 0
            }
            return count
        }()

        if existingSize == expectedLength && expectedLength > 0 {
            return
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("SideA-Updater/2", forHTTPHeaderField: "User-Agent")
        if existingSize > 0 {
            request.setValue("bytes=\(existingSize)-", forHTTPHeaderField: "Range")
            if let savedETag = try? String(contentsOf: etagURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !savedETag.isEmpty {
                request.setValue(savedETag, forHTTPHeaderField: "If-Range")
            }
        }

        let (bytes, response) = try await session.bytes(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw StageError.badStatus(0)
        }

        if http.statusCode == 416 && existingSize > 0 {
            // Range not satisfiable: reset partial file and retry from offset 0 once.
            try? fm.removeItem(at: partURL)
            try? fm.removeItem(at: etagURL)
            try await fetchResumable(from: url, to: partURL, etagURL: etagURL, expectedLength: expectedLength)
            return
        }

        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw StageError.badStatus(http.statusCode)
        }

        if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
            // swiftlint:disable:next swallowed_try -- best-effort ETag hint for future Range resume
            try? PrivateFile.write(text: etag, to: etagURL)
        }

        let appending: Bool
        if http.statusCode == 206 && existingSize > 0 {
            let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            guard contentRange.hasPrefix("bytes \(existingSize)-") else {
                // Server returned an unexpected byte range; reset partial file so next retry starts cleanly at 0.
                try? fm.removeItem(at: partURL)
                try? fm.removeItem(at: etagURL)
                throw StageError.badStatus(http.statusCode)
            }
            appending = true
        } else {
            try? fm.removeItem(at: partURL)
            fm.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            appending = false
        }

        let writer = try FileHandle(forWritingTo: partURL)
        defer {
            // swiftlint:disable:next swallowed_try -- closing staging file handle after streaming
            try? writer.close()
        }
        if appending {
            try writer.seekToEnd()
        }

        // Stream incoming bytes into the partial file in 64 KiB chunks so any network interruption preserves progress.
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 65_536 {
                    try writer.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty {
                try writer.write(contentsOf: buffer)
            }
        } catch {
            if !buffer.isEmpty {
                // swiftlint:disable:next swallowed_try -- flush already-received bytes before propagating network error
                try? writer.write(contentsOf: buffer)
            }
            throw error
        }
    }

    private func saveSignedAppcastCopy(_ data: Data) {
        let fm = FileManager.default
        // swiftlint:disable:next swallowed_try -- best-effort cache directory creation
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // swiftlint:disable:next swallowed_try -- best-effort signed appcast mirror
        try? data.write(to: cachedAppcastURL, options: .atomic)
    }

    private func loadIndex() -> [CacheIndexEntry] {
        guard let data = try? Data(contentsOf: indexURL),
              let entries = try? JSONDecoder().decode([CacheIndexEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private func saveIndex(_ entries: [CacheIndexEntry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        // swiftlint:disable:next swallowed_try -- best-effort cache index update
        try? PrivateFile.write(text: String(decoding: data, as: UTF8.self), to: indexURL)
    }

    private func removeIndexEntry(sha256: String) {
        saveIndex(loadIndex().filter { $0.sha256 != sha256 })
    }

    static func archiveFormat(for url: URL) -> String? {
        let lower = url.lastPathComponent.lowercased()
        if lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz") { return "tar.xz" }
        if lower.hasSuffix(".zip") { return "zip" }
        return nil
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
