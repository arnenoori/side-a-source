import CryptoKit
import Darwin
import Foundation
import Network
@testable import SideA
import SideACore
import Testing

private final class TestBundleAnchor {}

private func tempUpdatesRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("sa-upd-\(UUID().uuidString.prefix(8))", isDirectory: true)
}

private func compiledSideARecoveryURL() throws -> URL {
    let dir = Bundle(for: TestBundleAnchor.self).bundleURL.deletingLastPathComponent()
    let candidate = dir.appendingPathComponent("SideARecovery")
    try #require(FileManager.default.isExecutableFile(atPath: candidate.path), "SideARecovery binary not built at \(candidate.path)")
    return candidate
}

private func makeFixtureBundle(at url: URL, build: String, version: String) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS", isDirectory: true), withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "CFBundleIdentifier": "com.arnenoori.sidea",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: url.appendingPathComponent("Contents/Info.plist"))
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url.appendingPathComponent("Contents/MacOS/SideA"))
}

private func readFixtureBuild(at bundleURL: URL) -> String? {
    guard let dict = NSDictionary(contentsOf: bundleURL.appendingPathComponent("Contents/Info.plist")) else { return nil }
    return dict["CFBundleVersion"] as? String
}

/// Minimal port-0 loopback HTTP fixture server supporting ETag/304 and HTTP Range/206 resumption.
private final class FixtureUpdateServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.update.server")
    private var listener: NWListener?
    private let lock = NSLock()
    private var started = false
    private let appcastBody: Data
    private let appcastETag: String
    private let artifactBody: Data
    private let artifactETag = "\"art-v1\""
    private(set) var artifactRequests = 0
    private(set) var sawRangeHeader = false
    var corruptArtifact = false

    init(appcastBody: Data, appcastETag: String = "\"etag-1\"", artifactBody: Data) {
        self.appcastBody = appcastBody
        self.appcastETag = appcastETag
        self.artifactBody = artifactBody
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        return try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state, let port = listener.port?.rawValue {
                    let fire = self.lock.withLock { () -> Bool in
                        guard !self.started else { return false }
                        self.started = true
                        return true
                    }
                    if fire { cont.resume(returning: port) }
                } else if case .failed(let err) = state {
                    let fire = self.lock.withLock { () -> Bool in
                        guard !self.started else { return false }
                        self.started = true
                        return true
                    }
                    if fire { cont.resume(throwing: err) }
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener?.cancel(); listener = nil }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data else { conn.cancel(); return }
            let text = String(decoding: data, as: UTF8.self)
            let lines = text.components(separatedBy: "\r\n")
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() where !line.isEmpty {
                if let idx = line.firstIndex(of: ":") {
                    headers[line[..<idx].lowercased()] = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                }
            }
            if path == "/appcast.xml" {
                if headers["if-none-match"] == self.appcastETag {
                    self.reply("304 Not Modified", headers: ["ETag": self.appcastETag], body: Data(), on: conn)
                } else {
                    self.reply("200 OK", headers: ["ETag": self.appcastETag, "Content-Type": "application/xml"], body: self.appcastBody, on: conn)
                }
                return
            }
            if path == "/SideA-0.5.76-macOS-universal.tar.xz" {
                let (body, etag, corrupt) = self.lock.withLock { () -> (Data, String, Bool) in
                    self.artifactRequests += 1
                    return (self.artifactBody, self.artifactETag, self.corruptArtifact)
                }
                var outBody = body
                if corrupt && !outBody.isEmpty { outBody[0] ^= 0xFF }
                if let range = headers["range"], range.hasPrefix("bytes="),
                   let offset = Int(range.dropFirst("bytes=".count).replacingOccurrences(of: "-", with: "")) {
                    self.lock.withLock { self.sawRangeHeader = true }
                    if offset >= outBody.count {
                        self.reply("416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(outBody.count)"], body: Data(), on: conn)
                    } else {
                        self.reply("206 Partial Content", headers: [
                            "ETag": etag,
                            "Content-Range": "bytes \(offset)-\(outBody.count - 1)/\(outBody.count)",
                        ], body: Data(outBody[offset...]), on: conn)
                    }
                } else {
                    self.reply("200 OK", headers: ["ETag": etag], body: outBody, on: conn)
                }
                return
            }
            self.reply("404 Not Found", headers: [:], body: Data(), on: conn)
        }
    }

    private func reply(_ status: String, headers: [String: String], body: Data, on conn: NWConnection) {
        var head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }
}

@Suite("Updater End-to-End Integration Proofs")
struct UpdaterIntegrationTests {
    @Test func conditionalETagResumableRangeCacheReuseAndCorruptRejection() async throws {
        let root = tempUpdatesRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let artifactBytes = Data(repeating: 0x42, count: 4096)
        let artSig = try priv.signature(for: artifactBytes).base64EncodedString()

        let xml = Data("""
        <?xml version="1.0" standalone="yes"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>
            <item>
              <sparkle:version>84</sparkle:version>
              <sparkle:shortVersionString>0.5.76</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <enclosure url="https://example.com/SideA-0.5.76-macOS-universal.tar.xz" length="\(artifactBytes.count)" sparkle:edSignature="\(artSig)"/>
            </item>
          </channel>
        </rss>
        """.utf8)
        let signedFeed = try SparkleSignature.signAppcast(xml, privateKey: priv)

        let server = FixtureUpdateServer(appcastBody: signedFeed, appcastETag: "\"v84\"", artifactBody: artifactBytes)
        let port = try await server.start()
        defer { server.stop() }

        let feedURL = try #require(URL(string: "http://127.0.0.1:\(port)/appcast.xml"))
        let payloadURL = try #require(URL(string: "http://127.0.0.1:\(port)/SideA-0.5.76-macOS-universal.tar.xz"))
        let stager = ArtifactStager(root: root)

        // Conditional ETag: 200 -> 304 Not Modified.
        guard case .verified = await stager.fetchSignedFeed(url: feedURL, publicKeyBase64: pubB64) else {
            Issue.record("Expected verified feed"); return
        }
        guard case .notModified = await stager.fetchSignedFeed(url: feedURL, publicKeyBase64: pubB64) else {
            Issue.record("Expected 304 Not Modified on matching ETag"); return
        }

        // Resumable Range (206) from pre-seeded 1024-byte .part file + zero-network cache hit.
        let payload = UpdatePayload(kind: .full, url: payloadURL, length: UInt64(artifactBytes.count), edSignature: artSig)
        let item = SignedAppcastItem(build: "84", version: "0.5.76", enclosure: payload)
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let keyHash = ArtifactStager.sha256Hex(Data(payloadURL.absoluteString.utf8)).prefix(16)
        try Data(artifactBytes.prefix(1024)).write(to: stagingDir.appendingPathComponent("84-\(keyHash).part"))

        let staged = try await stager.downloadAndVerify(item: item, payload: payload, publicKeyBase64: pubB64)
        #expect(server.sawRangeHeader && server.artifactRequests == 1)
        let hit = try await stager.downloadAndVerify(item: item, payload: payload, publicKeyBase64: pubB64)
        #expect(hit.sha256 == staged.sha256 && server.artifactRequests == 1)

        // Evict then inject corrupt bytes: Ed25519 verification must fail and purge .part.
        await stager.evict(build: "84")
        server.corruptArtifact = true
        await #expect(throws: ArtifactStager.StageError.self) {
            _ = try await stager.downloadAndVerify(item: item, payload: payload, publicKeyBase64: pubB64)
        }
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        #expect(leftover.isEmpty)
    }

    @Test func loopbackCacheServerPreservesExtensionStreamsLargePayloadAndMatchesURL() async throws {
        let root = tempUpdatesRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appcast = Data("<rss>signed</rss>".utf8)
        // 256 KiB payload spans multiple 64 KiB streaming chunks.
        let artifact = Data((0..<262_144).map { UInt8($0 & 0xFF) })
        let sha = ArtifactStager.sha256Hex(artifact)
        let file = root.appendingPathComponent(sha)
        try artifact.write(to: file)

        let remoteDeltaURL = try #require(URL(string: "https://github.com/arnenoori/side-a-releases/releases/download/v0.5.76/SideA84-83.delta"))
        let unrelatedURL = try #require(URL(string: "https://github.com/arnenoori/side-a-releases/releases/download/v0.5.76/SideA-0.5.76-macOS-universal.tar.xz"))
        let server = LoopbackCacheServer(
            appcastBytes: appcast,
            artifactSHA256: sha,
            artifactFileURL: file,
            originalFilename: "SideA84-83.delta",
            expectedRemoteURL: remoteDeltaURL
        )
        _ = try await server.start()
        defer { server.stop() }

        let feedURL = try #require(server.feedURL)
        let artifactURL = try #require(server.artifactURL)
        #expect(artifactURL.pathExtension == "delta")
        #expect(artifactURL.lastPathComponent == "SideA84-83.delta")

        // RouteBox ONLY redirects when Sparkle's exact request URL matches the staged payload URL.
        let routeBox = LoopbackRouteBox(defaultFeedURL: nil)
        routeBox.set(LoopbackRouteBox.Route(
            targetBuild: "84",
            feedURL: feedURL,
            expectedRemoteURL: remoteDeltaURL,
            localArtifactURL: artifactURL
        ))
        #expect(routeBox.targetBuild() == "84")
        #expect(routeBox.redirect(requestURL: remoteDeltaURL) == artifactURL)
        #expect(routeBox.redirect(requestURL: unrelatedURL) == nil)

        // Wrong path token is refused with 403 Forbidden (no HTTP headers needed, so nothing can leak externally).
        let wrongTokenURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/badtoken/artifact/\(sha)/SideA84-83.delta"))
        let (_, deniedResp) = try await URLSession.shared.data(from: wrongTokenURL)
        #expect((deniedResp as? HTTPURLResponse)?.statusCode == 403)

        // Token-scoped streaming request preserves Content-Disposition filename and byte-exact content.
        let (gotBytes, resp) = try await URLSession.shared.data(from: artifactURL)
        let http = try #require(resp as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Disposition") == "attachment; filename=\"SideA84-83.delta\"")
        #expect(http.suggestedFilename == "SideA84-83.delta")
        #expect(gotBytes == artifact)
    }

    @Test func sideARecoveryEndToEndApplyAndAtomicRollback() async throws {
        let recoveryBin = try compiledSideARecoveryURL()
        let root = tempUpdatesRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // 1. Create fixture installed Side A.app (build 83) and candidate Side A.app (build 84) packed into a real .tar.xz.
        let installedApp = root.appendingPathComponent("Side A.app", isDirectory: true)
        try makeFixtureBundle(at: installedApp, build: "83", version: "0.5.75")

        let build84Dir = root.appendingPathComponent("build84", isDirectory: true)
        let build84App = build84Dir.appendingPathComponent("Side A.app", isDirectory: true)
        try makeFixtureBundle(at: build84App, build: "84", version: "0.5.76")
        let archiveURL = root.appendingPathComponent("SideA-0.5.76-macOS-universal.tar.xz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cJf", archiveURL.path, "-C", build84Dir.path, "Side A.app"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)

        let archiveBytes = try Data(contentsOf: archiveURL)
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let sigB64 = try priv.signature(for: archiveBytes).base64EncodedString()

        // 2. Stage archive via ArtifactStager (into extensionless updates/cache/<sha256>!) over loopback HTTP.
        let updatesRoot = root.appendingPathComponent("updates", isDirectory: true)
        let server = FixtureUpdateServer(appcastBody: Data(), artifactBody: archiveBytes)
        let port = try await server.start()
        defer { server.stop() }
        let payloadURL = try #require(URL(string: "http://127.0.0.1:\(port)/SideA-0.5.76-macOS-universal.tar.xz"))
        let payload = UpdatePayload(kind: .full, url: payloadURL, length: UInt64(archiveBytes.count), edSignature: sigB64)
        let item = SignedAppcastItem(build: "84", version: "0.5.76", enclosure: payload)
        let stager = ArtifactStager(root: updatesRoot)
        let staged = try await stager.downloadAndVerify(item: item, payload: payload, publicKeyBase64: pubB64)
        let cachedPath = await stager.cachedFileURL(sha256: staged.sha256)
        #expect(cachedPath.pathExtension.isEmpty)

        // 3. Invalid Ed25519 signature MUST fail before touching the bundle or writing READY.
        let badRun = Process()
        badRun.executableURL = recoveryBin
        badRun.arguments = [
            "--apply", "--skip-team-check-for-tests",
            "--artifact", cachedPath.path, "--format", "tar.xz",
            "--signature", Data(repeating: 0, count: 64).base64EncodedString(),
            "--expected-length", String(archiveBytes.count),
            "--public-key", pubB64,
            "--target-build", "84", "--target-version", "0.5.76",
            "--app", installedApp.path, "--updates-root", updatesRoot.path,
            "--relaunch", "0",
        ]
        let badOut = Pipe()
        badRun.standardOutput = badOut
        try badRun.run()
        badRun.waitUntilExit()
        #expect(badRun.terminationStatus != 0)
        #expect(String(decoding: badOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).isEmpty)
        #expect(readFixtureBuild(at: installedApp) == "83")

        // 4. Valid --apply against extensionless cached file succeeds, signals READY, swaps to build 84, and snapshots LKG 83.
        let applyRun = Process()
        applyRun.executableURL = recoveryBin
        applyRun.arguments = [
            "--apply", "--skip-team-check-for-tests",
            "--artifact", cachedPath.path, "--format", "tar.xz",
            "--signature", sigB64,
            "--expected-length", String(archiveBytes.count),
            "--public-key", pubB64,
            "--target-build", "84", "--target-version", "0.5.76",
            "--app", installedApp.path, "--updates-root", updatesRoot.path,
            "--relaunch", "0",
        ]
        let applyOut = Pipe()
        applyRun.standardOutput = applyOut
        try applyRun.run()
        let stdoutText = String(decoding: applyOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        applyRun.waitUntilExit()
        #expect(applyRun.terminationStatus == 0)
        #expect(stdoutText == "READY\n")
        #expect(readFixtureBuild(at: installedApp) == "84")

        let healthStore = UpdateHealthStore(root: updatesRoot)
        #expect(readFixtureBuild(at: healthStore.lkgBundleURL) == "83")
        #expect(healthStore.loadSentinel()?.targetBuild == "84")
        #expect(healthStore.loadSentinel()?.launchCount == 0)

        // 5. Unified crash-loop threshold (>= maxStartupCrashes == 2):
        // launch 1 (0 -> 1) monitors, launch 2 (1 -> 2) monitors, 3rd entry sees launchCount == 2 >= 2 -> rollbackRequired.
        if case .monitoring(let s1) = healthStore.recordStartup(installedBuild: "84") { #expect(s1.launchCount == 1) } else { Issue.record("Expected monitoring 1") }
        if case .monitoring(let s2) = healthStore.recordStartup(installedBuild: "84") { #expect(s2.launchCount == 2) } else { Issue.record("Expected monitoring 2") }
        if case .rollbackRequired(let s3) = healthStore.recordStartup(installedBuild: "84") { #expect(s3.launchCount == 2) } else { Issue.record("Expected rollbackRequired") }

        // 6. Real --rollback signals READY after LKG staging, restores build 83, blacklists 84, and clears sentinel.
        let rbPipe = Pipe()
        let rbRun = Process()
        rbRun.executableURL = recoveryBin
        rbRun.standardOutput = rbPipe
        rbRun.arguments = [
            "--rollback", "--skip-team-check-for-tests",
            "--app", installedApp.path, "--updates-root", updatesRoot.path,
            "--bad-build", "84", "--relaunch", "0",
        ]
        try rbRun.run()
        let rbStdout = String(decoding: rbPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        rbRun.waitUntilExit()
        #expect(rbRun.terminationStatus == 0)
        #expect(rbStdout == "READY\n")
        #expect(readFixtureBuild(at: installedApp) == "83")
        #expect(healthStore.loadBlacklist().contains("84"))
        #expect(healthStore.loadSentinel() == nil)
    }

    @MainActor @Test func freshDefaultsPersistsAutomaticUpdatesAndCustomRelocationFolderRecognized() throws {
        let suiteName = "test.updates.prefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updates = Updates(defaults: defaults, version: "0.5.75", build: "83", root: tempUpdatesRoot(), appWritable: true)
        #expect(updates.automaticallyUpdates)
        #expect(defaults.object(forKey: "SideAAutomaticallyUpdates") as? Bool == true)

        // Persisted custom relocation folder is recognized as .writable rather than .needsRelocation.
        let customRoot = tempUpdatesRoot()
        defer { try? FileManager.default.removeItem(at: customRoot) }
        let appURL = customRoot.appendingPathComponent("Side A.app", isDirectory: true)
        try makeFixtureBundle(at: appURL, build: "83", version: "0.5.75")
        if case .needsRelocation(.outsideApplications) = AppCopies.locationStatus(bundleURL: appURL, defaults: defaults) {
            // Expected before custom folder is persisted.
        } else {
            Issue.record("Expected outsideApplications before custom folder is saved")
        }
        defaults.set(customRoot.resolvingSymlinksInPath().path, forKey: "SideACustomInstallFolder")
        if case .writable = AppCopies.locationStatus(bundleURL: appURL, defaults: defaults) {
            // Expected once custom folder is persisted.
        } else {
            Issue.record("Expected writable once custom relocation folder is persisted")
        }
    }

    @MainActor @Test func poolProxyDrainRejectsNewRequestsAndRecoversOnCancel() async throws {
        let store = AccountStore(demo: true, root: tempUpdatesRoot())
        let key = String(repeating: "a", count: 64)
        let pool = PoolProxy(key: key, decisions: store)
        let port = try await pool.start(port: 0)
        defer { pool.stop() }

        let healthURL = try #require(URL(string: "http://127.0.0.1:\(port)/side-a/health"))
        var req = URLRequest(url: healthURL)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let (_, okResp) = try await URLSession.shared.data(for: req)
        #expect((okResp as? HTTPURLResponse)?.statusCode == 200)

        pool.beginDrain()
        let drained = await pool.waitForDrain(timeout: 1)
        #expect(pool.isDraining && drained)
        let (_, drainResp) = try await URLSession.shared.data(for: req)
        #expect((drainResp as? HTTPURLResponse)?.statusCode == 503)

        pool.cancelDrain()
        #expect(!pool.isDraining)
        let (_, resumedResp) = try await URLSession.shared.data(for: req)
        #expect((resumedResp as? HTTPURLResponse)?.statusCode == 200)
    }
}
