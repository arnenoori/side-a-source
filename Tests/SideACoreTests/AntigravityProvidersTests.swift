import Foundation
import SideACore
import SideAProtocol
import Testing

@Suite struct AntigravityProvidersTests {
    // agy 1.5.24 with two model groups and an untouched weekly bucket.
    private let usage = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.639,"reset_time":"2026-12-10T03:56:21Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":1.1,"reset_time":-1}]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"claude-gpt-5h","window":"5h","remaining_fraction":-0.1,"reset_time":"2026-12-04T08:00:00.125+01:00"},
        {"id":"claude-gpt-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}
    ]}}}
    """

    @Test func normalizesEveryBucketAndPicksTheMaximumForEachSummary() throws {
        let parsed = try AntigravityUsageParser.parse(Data(usage.utf8))
        #expect(!parsed.stale)
        #expect(parsed.windows.map(\.id) == ["five_hour", "seven_day", "gemini-weekly", "gemini-5h", "claude-gpt-5h", "claude-gpt-weekly"])
        #expect(parsed.windows.map(\.label) == ["5-hour", "Weekly", "Gemini Weekly", "Gemini 5h", "Claude/GPT 5h", "Claude/GPT Weekly"])
        #expect(parsed.fiveHour?.percent == 100)
        #expect(parsed.fiveHour?.resetsAt == 1_796_367_600.125)
        let weekly = try #require(parsed.weekly)
        #expect(abs(weekly.percent - 36.1) < 0.000_001)
        #expect(weekly.resetsAt == 1_796_874_981)
        #expect(parsed.windows[3].percent == 0)
        #expect(parsed.windows[3].resetsAt == nil)
        #expect(parsed.windows.last?.resetsAt == nil)
    }

    @Test func reportsTheCLIStatusAndRejectsMalformedUsage() {
        #expect(throws: AntigravityUsageParser.Failure.unsuccessful(status: "FAILED")) {
            try AntigravityUsageParser.parse(Data(#"{"status":"FAILED","command":null}"#.utf8))
        }
        for invalid in ["{", "[]", #"{"status":"SUCCESS","command":{}}"#, usage.replacingOccurrences(of: "0.639", with: "true"),
                        usage.replacingOccurrences(of: "1970-01-01T00:00:00Z", with: "2026-02-30T00:00:00Z"),
                        usage.replacingOccurrences(of: "1970-01-01T00:00:00Z", with: "2026-12-10T03:56:21+00:60")] {
            #expect(throws: AntigravityUsageParser.Failure.malformedPayload) {
                try AntigravityUsageParser.parse(Data(invalid.utf8))
            }
        }
    }

    @Test func groupsEffortsAndKeepsStandaloneIDsFromAgy1524() {
        let models = AntigravityModelsParser.parse("""
        Fetching available models...
        gemini-4-carbon-high\tGemini 4 Carbon (High)
        gemini-pro-orchestrator-argon\tGemini Pro Orchestrator (Argon)
        gemini-4-carbon-low\tGemini 4 Carbon - Low
        gemini-4-carbon-xhigh\tGemini 4 Carbon (Extra high)
        gemini-4-carbon-max\tGemini 4 Carbon Max
        gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
        gemini-4-carbon-max\tDuplicate
        """)
        #expect(models == [
            ModelOption(id: "gemini-4-carbon", title: "Gemini 4 Carbon", agent: .antigravity, efforts: [.low, .medium, .high, .xhigh, .max]),
            ModelOption(id: "gemini-pro-orchestrator-argon", title: "Gemini Pro Orchestrator (Argon)", agent: .antigravity)
        ])
    }

    @Test(arguments: [
        ("1.4.9", false, false, false), ("1.5.0", true, false, false), ("1.5.1", true, true, false),
        ("1.5.22", true, true, true), ("agy 1.5.24", true, true, true), ("1.5.22-rc.1", true, true, false)
    ])
    func gatesFeaturesByRelease(_ text: String, _ steering: Bool, _ openModels: Bool, _ usage: Bool) throws {
        let version = try #require(AntigravityVersion(text))
        #expect(version.supportsSteering == steering)
        #expect(version.supportsOpenModels == openModels)
        #expect(version.supportsUsageCommand == usage)
    }

    @Test func validatesVersionsAndMapsPermissionModes() {
        #expect(AntigravityVersion("1.5") == nil)
        #expect(AntigravityVersion("1.5.22-01") == nil)
        #expect(AntigravityVersion("1.5.24+build") == AntigravityVersion("agy 1.5.24"))
        #expect(AntigravityMode.allCases.map(\.rawValue) == ["default", "accept-edits", "plan", "auto", "bypassPermissions"])
        #expect(AntigravityMode.allCases.map(\.title) == ["Ask", "Accept edits", "Plan", "Auto", "Bypass permissions"])
        #expect(AntigravityMode.allCases.map(\.arguments) == [
            [], ["--mode", "accept-edits"], ["--mode", "plan"], ["--mode", "auto"], ["--dangerously-skip-permissions"]
        ])
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3"), "Requires Python for the stdio fixture"))
    func initializesAndAuthenticatesAgainstFakeAgy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("agy")
        try Self.fakeACP.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let profile = folder.appendingPathComponent("profile").path
        let provider = ProviderInstance(id: "alex-agy", driver: .antigravity, displayName: "Alex",
                                        environment: [ProviderEnvVar(name: "TEST_VALUE", secretRef: "test-ref", sensitive: true)],
                                        profileDirectory: profile)
        let version = try #require(AntigravityVersion("agy 1.5.24"))
        let runtime = try AntigravityACPRuntime(provider: provider, executable: executable, version: version, workingDirectory: folder,
                                                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                                                secretResolver: InMemoryProviderSecretResolver(["test-ref": "test-value"]))
        let client = try runtime.makeClient(requestTimeout: .seconds(3))
        do {
            let initialized = try await client.initialize()
            #expect(initialized.agentInfo?.version == "1.5.24")
            try await runtime.authenticate(client)
            try await runtime.setModel("gemini-4-carbon", sessionID: "fake-session", client: client)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }

    private static let fakeACP = #"""
    #!/usr/bin/python3
    import json, os, sys

    assert sys.argv[1:] == ["acp", "--gemini-dir", os.environ["GEMINI_HOME"]]
    assert os.path.realpath(os.environ["GEMINI_HOME"]) == os.path.join(os.getcwd(), "profile")
    assert os.environ["TEST_VALUE"] == "test-value"
    assert os.environ["SSH_CONNECTION"]
    authenticated = False
    for line in sys.stdin:
        msg = json.loads(line)
        method = msg["method"]
        if method == "initialize":
            assert msg["params"]["protocolVersion"] == 1
            result = {"protocolVersion": 1, "agentInfo": {"name": "Fake agy", "version": "1.5.24"}}
        elif method == "authenticate":
            assert msg["params"] == {"methodId": "oauth-personal"}
            authenticated = True
            result = None
        else:
            assert method == "session/set_model" and authenticated
            assert msg["params"] == {"modelId": "gemini-4-carbon", "sessionId": "fake-session"}
            result = None
        print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)
    """#
}
