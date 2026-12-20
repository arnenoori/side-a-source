import Foundation
import Network
import Security

/// Ephemeral, token-authenticated `127.0.0.1:0` HTTP server that feeds Sparkle's `Downloader.xpc`
/// the verbatim Ed25519-signed `appcast.xml` and streams verified artifact bytes from disk
/// while preserving the exact original filename/extension so Sparkle selects the right unarchiver.
final class LoopbackCacheServer: @unchecked Sendable {
    private static let streamChunkSize = 65_536

    private let queue = DispatchQueue(label: "com.arnenoori.sidea.update-loopback")
    private var listener: NWListener?
    private let appcastBytes: Data
    private let appcastPath: String
    private let artifactPath: String
    private let artifactFileURL: URL
    let originalFilename: String
    let expectedRemoteURL: URL
    let token: String
    private(set) var port: UInt16 = 0

    init(appcastBytes: Data, artifactSHA256: String, artifactFileURL: URL, originalFilename: String, expectedRemoteURL: URL) {
        self.appcastBytes = appcastBytes
        let sanitized = Self.sanitizeFilename(originalFilename)
        let generatedToken = Self.randomToken()
        self.originalFilename = sanitized
        self.expectedRemoteURL = expectedRemoteURL
        self.token = generatedToken
        self.appcastPath = "/\(generatedToken)/appcast.xml"
        self.artifactPath = "/\(generatedToken)/artifact/\(artifactSHA256)/\(sanitized)"
        self.artifactFileURL = artifactFileURL
    }

    var feedURL: URL? {
        port > 0 ? URL(string: "http://127.0.0.1:\(port)\(appcastPath)") : nil
    }

    var artifactURL: URL? {
        guard port > 0 else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = artifactPath
        return components.url
    }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let raw = listener.port?.rawValue, resumed.claim() {
                        continuation.resume(returning: raw)
                    }
                case .failed(let error), .waiting(let error):
                    listener.cancel()
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        port = boundPort
        return boundPort
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] chunk, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            var combined = buffer
            if let chunk { combined.append(chunk) }
            let separator = Data("\r\n\r\n".utf8)
            if let range = combined.range(of: separator) {
                self.respond(to: combined[..<range.lowerBound], on: connection)
                return
            }
            if isComplete || combined.count > 32_768 {
                connection.cancel()
                return
            }
            self.receiveRequest(on: connection, buffer: combined)
        }
    }

    private func respond(to headerData: Data, on connection: NWConnection) {
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendMemory(status: "400 Bad Request", contentType: "text/plain", body: Data(), on: connection)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendMemory(status: "400 Bad Request", contentType: "text/plain", body: Data(), on: connection)
            return
        }
        let method = String(parts[0])
        let rawTarget = String(parts[1]).split(separator: "?").first.map(String.init) ?? ""
        let decodedPath = rawTarget.removingPercentEncoding ?? rawTarget
        guard method == "GET" || method == "HEAD" else {
            sendMemory(status: "405 Method Not Allowed", contentType: "text/plain", body: Data(), on: connection)
            return
        }
        // Authenticate via the unguessable 256-bit path token (so no custom HTTP header can ever leak to remote hosts).
        let pathSegments = decodedPath.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: true)
        guard let providedToken = pathSegments.first.map(String.init),
              Self.constantTimeEqual(providedToken, token) else {
            sendMemory(status: "403 Forbidden", contentType: "text/plain", body: Data(), on: connection)
            return
        }
        if decodedPath == appcastPath {
            sendMemory(
                status: "200 OK",
                contentType: "application/xml; charset=utf-8",
                body: method == "HEAD" ? Data() : appcastBytes,
                explicitLength: appcastBytes.count,
                on: connection
            )
            return
        }
        if decodedPath == artifactPath {
            streamArtifact(headOnly: method == "HEAD", on: connection)
            return
        }
        sendMemory(status: "404 Not Found", contentType: "text/plain", body: Data(), on: connection)
    }

    private func streamArtifact(headOnly: Bool, on connection: NWConnection) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: artifactFileURL.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let handle = try? FileHandle(forReadingFrom: artifactFileURL) else {
            sendMemory(status: "404 Not Found", contentType: "text/plain", body: Data(), on: connection)
            return
        }
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Content-Disposition: attachment; filename=\"\(originalFilename)\"\r\n"
            + "Content-Length: \(size)\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil || headOnly {
                Self.closeQuietly(handle)
                connection.cancel()
                return
            }
            self?.sendNextChunk(from: handle, on: connection)
        })
    }

    private func sendNextChunk(from handle: FileHandle, on connection: NWConnection) {
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: Self.streamChunkSize)
        } catch {
            Self.closeQuietly(handle)
            connection.cancel()
            return
        }
        guard let chunk, !chunk.isEmpty else {
            Self.closeQuietly(handle)
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil {
                Self.closeQuietly(handle)
                connection.cancel()
                return
            }
            self?.sendNextChunk(from: handle, on: connection)
        })
    }

    private func sendMemory(status: String, contentType: String, body: Data, explicitLength: Int? = nil, on connection: NWConnection) {
        let length = explicitLength ?? body.count
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func closeQuietly(_ handle: FileHandle) {
        // swiftlint:disable:next swallowed_try -- closing read-only streaming file descriptor
        try? handle.close()
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = String(base.unicodeScalars.filter { allowed.contains($0) })
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "update.tar.xz" : cleaned
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
