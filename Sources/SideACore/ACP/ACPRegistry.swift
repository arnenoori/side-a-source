import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ACPRegistryIndex: Codable, Equatable, Sendable {
    public let version: String
    public let agents: [ACPRegistryAgent]

    public func search(_ query: String) -> [ACPRegistryAgent] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return agents.filter { agent in
            let fields = [agent.id, agent.name, agent.description ?? ""]
            return terms.allSatisfy { term in fields.contains { $0.localizedCaseInsensitiveContains(term) } }
        }
    }
}

public struct ACPRegistryAgent: Codable, Equatable, Sendable, Identifiable {
    public struct Distribution: Codable, Equatable, Sendable {
        public struct Package: Codable, Equatable, Sendable {
            public let package: String
            public let args: [String]?
            public let env: [String: String]?
        }

        public struct Binary: Codable, Equatable, Sendable {
            public let cmd: String
            public let args: [String]?
            public let env: [String: String]?
        }

        public let npx: Package?
        public let uvx: Package?
        public let binary: [String: Binary]?
    }

    public let id: String
    public let name: String
    public let version: String
    public let description: String?
    public let icon: String?
    public let distribution: Distribution

    public enum Installation: String, CaseIterable, Sendable { case npx, uvx, binary }

    /// Explicit selection keeps a missing local binary from becoming an implicit package installation.
    public func resolve(_ installation: Installation, environment: [String: String], workingDirectory: URL? = nil,
                        localBinary: URL? = nil, platform: String = ACPRegistry.platform) throws -> ACPProcessLaunchConfig {
        let command: URL
        let args: [String]
        let defaults: [String: String]
        switch installation {
        case .npx, .uvx:
            let npm = installation == .npx
            guard let pkg = npm ? distribution.npx : distribution.uvx else { throw ACPRegistryError.distributionUnavailable }
            let pattern = npm ? #"\A(?:@[a-zA-Z0-9][a-zA-Z0-9._-]*/)?[a-zA-Z0-9][a-zA-Z0-9._-]*(?:@[a-zA-Z0-9][a-zA-Z0-9._+-]*)?\z"#
                : #"\A[a-zA-Z0-9][a-zA-Z0-9._-]*(?:(?:@|==)[a-zA-Z0-9][a-zA-Z0-9._+-]*)?\z"#
            guard pkg.package.utf8.count <= 256, ProviderRegistryStore.matches(pkg.package, pattern) else {
                throw ACPRegistryError.invalidPackage
            }
            command = try Self.executable(installation.rawValue, environment: environment)
            args = (npm ? ["--yes", "--"] : ["--"]) + [pkg.package] + (pkg.args ?? [])
            defaults = pkg.env ?? [:]
        case .binary:
            guard let entry = distribution.binary?[platform] else { throw ACPRegistryError.distributionUnavailable }
            command = try Self.binary(entry, localBinary: localBinary, environment: environment)
            args = entry.args ?? []
            defaults = entry.env ?? [:]
        }
        guard !args.contains(where: { $0.contains("\0") }),
              defaults.allSatisfy({ ProviderRegistryStore.validEnvironmentName($0.key) && !$0.value.contains("\0") }) else {
            throw ACPRegistryError.invalidDistribution
        }
        let merged = defaults.merging(environment) { _, value in value }
        return ACPProcessLaunchConfig(executable: command, arguments: args, environment: merged, workingDirectory: workingDirectory)
    }

    private static func binary(_ entry: Distribution.Binary, localBinary: URL?, environment: [String: String]) throws -> URL {
        if let localBinary {
            guard installed(localBinary) else { throw ACPRegistryError.localBinaryRequired }
            return localBinary
        }
        let name = entry.cmd.hasPrefix("./") ? String(entry.cmd.dropFirst(2)) : entry.cmd
        guard ProviderRegistryStore.matches(name, #"\A[A-Za-z0-9_][A-Za-z0-9._-]*\z"#),
              let executable = try? executable(name, environment: environment) else { throw ACPRegistryError.localBinaryRequired }
        return executable
    }

    private static func executable(_ name: String, environment: [String: String]) throws -> URL {
        let searchPaths = environment["PATH"]?.split(separator: ":") ?? []
        for path in searchPaths where path.hasPrefix("/") {
            let file = URL(fileURLWithPath: String(path), isDirectory: true).appendingPathComponent(name, isDirectory: false)
            if installed(file) { return file }
        }
        throw ACPRegistryError.executableUnavailable(name)
    }

    private static func installed(_ file: URL) -> Bool {
        let files = FileManager.default
        var directory: ObjCBool = false
        return file.isFileURL && files.fileExists(atPath: file.path, isDirectory: &directory)
            && !directory.boolValue && files.isExecutableFile(atPath: file.path)
    }
}

public enum ACPRegistryError: Error, Equatable, Sendable {
    case invalidURL
    case invalidResponse
    case responseTooLarge
    case invalidID(String)
    case duplicateID(String)
    case invalidIconURL(agentID: String)
    case invalidPackage
    case invalidDistribution
    case distributionUnavailable
    case localBinaryRequired
    case executableUnavailable(String)
}

public actor ACPRegistry {
    public typealias Fetch = @Sendable (URL) async throws -> Data

    public static let registryURL = "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"

    public static var platform: String {
        #if os(macOS)
        let system = "darwin"
        #else
        let system = "linux"
        #endif
        #if arch(arm64)
        return system + "-aarch64"
        #else
        return system + "-x86_64"
        #endif
    }

    private let cacheFile: URL?
    private let ttl: TimeInterval
    private let fetch: Fetch
    private var cached: Cache?
    private var refresh: Task<Cache, Error>?

    private struct Cache: Codable, Sendable {
        let fetchedAt: Date
        let index: ACPRegistryIndex
    }

    public init(root: URL? = nil, ttl: TimeInterval = 3600, fetch: @escaping Fetch = ACPRegistry.fetchOfficial) {
        cacheFile = root?.appendingPathComponent("acp-registry.json", isDirectory: false)
        self.ttl = ttl
        self.fetch = fetch
    }

    public func catalog(forceRefresh: Bool = false, now: Date = Date()) async throws -> ACPRegistryIndex {
        if cached == nil { cached = readCache() }
        if !forceRefresh, let cached, (0..<ttl).contains(now.timeIntervalSince(cached.fetchedAt)) { return cached.index }
        do {
            let updated = try await refreshed(at: now)
            try Task.checkCancellation()
            return updated.index
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let cached { return cached.index }
            throw error
        }
    }

    public static func decode(_ data: Data) throws -> ACPRegistryIndex {
        guard data.count <= 4 * 1024 * 1024 else { throw ACPRegistryError.responseTooLarge }
        let index = try JSONDecoder().decode(ACPRegistryIndex.self, from: data)
        try validate(index)
        return index
    }

    public static func fetchOfficial(_ url: URL) async throws -> Data {
        guard url.absoluteString == registryURL else { throw ACPRegistryError.invalidURL }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else { throw ACPRegistryError.invalidResponse }
        return data
    }

    private func refreshed(at date: Date) async throws -> Cache {
        if let refresh { return try await refresh.value }
        guard let url = URL(string: Self.registryURL) else { throw ACPRegistryError.invalidURL }
        let task = Task { [fetch] in Cache(fetchedAt: date, index: try Self.decode(await fetch(url))) }
        refresh = task
        defer { refresh = nil }
        let result = try await task.value
        cached = result
        if let cacheFile {
            do { try PrivateFiles.writePrivate(JSONEncoder().encode(result), to: cacheFile) }
            catch { /* The live index remains available if the optional disk cache cannot be updated. */ }
        }
        return result
    }

    private func readCache() -> Cache? {
        guard let cacheFile else { return nil }
        do {
            let cache = try PrivateFile.read(Cache.self, from: cacheFile)
            try Self.validate(cache.index)
            return cache
        } catch {
            return nil
        }
    }

    private static func validate(_ index: ACPRegistryIndex) throws {
        var ids = Set<String>()
        for agent in index.agents {
            guard ProviderRegistryStore.validRegistryID(agent.id) else { throw ACPRegistryError.invalidID(agent.id) }
            guard ids.insert(agent.id).inserted else { throw ACPRegistryError.duplicateID(agent.id) }
            if let icon = agent.icon, !ProviderRegistryStore.validIconURL(icon) { throw ACPRegistryError.invalidIconURL(agentID: agent.id) }
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
