import Foundation
import SideACore
import SideAProtocol

/// Why a delegate came back with no decision. Each one counts against it: twice in a call, and the call passes to the
/// next delegate for the rest of it.
enum CallDelegateFailure: Error, Equatable {
    case timedOut
    case failed(String)
    /// It answered, but not with a decision.
    case malformed

    /// For the log: a kind, never what the delegate said.
    var logName: String {
        switch self {
        case .timedOut: "timed out"
        case .failed(let kind): "failed: \(kind)"
        case .malformed: "no decision in its answer"
        }
    }
}

/// Who decides what a client delegation does (docs/remote/call.md): given what was said, the session and the last
/// instruction, it comes back with one `CallDecision`. It has no way to act; the broker carries the decision out exactly
/// as it does a function call from OpenAI's delegated model, under the same ledger, proposals and rules.
protocol CallDelegate: Sendable {
    /// For the log.
    var name: String { get }
    func decide(_ ask: CallDelegateAsk) async throws(CallDelegateFailure) -> CallDecision
    /// The call has started: get ready for its first decision.
    func warm(_ context: LiveCall.Context)
    /// The call has ended, or passed this delegate over: nothing of it may keep running.
    func close()
}

extension CallDelegate {
    func warm(_ context: LiveCall.Context) {}
    func close() {}
}

/// Claude on the user's own login: `claude -p`, as the account new `claude` commands use, from that account's clean Side A
/// profile (the bridge's `call-delegate` gives the launch, as `prime` runs it). No tools, no MCP servers, no skills or
/// slash commands, none of the user's customizations, no session saved; in an empty folder of its own, never a project;
/// the call's words in on stdin, quoted. With a `stream`, one process serves the whole call; without one, or once the
/// stream can't run, one process per decision.
struct ClaudeCallDelegate: CallDelegate {
    struct Launch: Decodable, Sendable, Equatable {
        let binary: String
        /// The whole environment: nothing of the app's own reaches the run.
        let env: [String: String]
        var account: String?
    }

    typealias Runner = @Sendable (_ binary: String, _ arguments: [String], _ environment: [String: String], _ input: Data, _ directory: URL,
                                  _ timeout: Double) async -> ProcessRunner.Result

    let launch: Launch
    /// Haiku: about 1 s a decision on a warm stream, 2.2–4.2 s for a process of its own (docs/remote/call.md).
    var model = "haiku"
    /// The ceiling on one decision, waiting for the stream included: past it, OpenAI's delegated model decides instead.
    var timeout: Double = 4
    var run: Runner = ClaudeCallDelegate.process
    /// The call's one warm process; nil runs a process per decision.
    var stream: ClaudeStream?

    var name: String { "claude" }

    /// `streaming`: one user message a line on stdin and one event a line on stdout, for as long as stdin stays open;
    /// `--max-turns` counts each message's own turns (checked on 2.1.332).
    static func arguments(model: String, streaming: Bool = false) -> [String] {
        let format = streaming ? ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"] : ["--output-format", "json"]
        return ["-p", "--model", model] + format + ["--system-prompt", LiveCallDelegation.system, "--tools", "", "--strict-mcp-config",
                                                    "--disable-slash-commands", "--safe-mode", "--no-session-persistence", "--max-turns", "1"]
    }

    func warm(_ context: LiveCall.Context) { stream?.open(context) }

    func close() { stream?.close() }

    func decide(_ ask: CallDelegateAsk) async throws(CallDelegateFailure) -> CallDecision {
        if stream?.armed == true { throw .failed("claude offered tools") }
        if let stream, stream.usable { return try await stream.decide(ask, within: timeout) }
        return try await once(ask)
    }

    /// One `claude -p` for this decision alone.
    func once(_ ask: CallDelegateAsk) async throws(CallDelegateFailure) -> CallDecision {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("SideA-call-\(UUID().uuidString)", isDirectory: true)
        do { try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch {
            throw .failed("no folder to run in")
        }
        defer { try? files.removeItem(at: folder) }
        let result = await run(launch.binary, Self.arguments(model: model), launch.env, Data(LiveCallDelegation.input(ask).utf8), folder, timeout)
        if result.timedOut { throw .timedOut }
        if result.launchError != nil { throw .failed("couldn't start claude") }
        switch LiveCallDelegation.fromCLI(result.output) {
        case .success(let decision): return decision
        case .failure(.malformed): throw .malformed
        case .failure(.failed(let kind)): throw .failed(kind)
        case .failure(.unreadable): throw .failed("exit \(result.status)")
        }
    }

    /// Only the launch's environment, none of the app's (a pool's base URL, a stray API key), in `directory`.
    static let process: Runner = { binary, arguments, environment, input, directory, timeout in
        await ProcessRunner.run(binary, arguments, environment: environment, removing: Array(ProcessInfo.processInfo.environment.keys), input: input,
                                timeout: timeout, directory: directory)
    }
}

/// OpenAI's delegated model, run by the Mac once Claude has failed twice in a call: the model, instructions and tools the
/// Live session gives it when there is no Claude login at all, with `store: false`.
struct ResponsesCallDelegate: CallDelegate {
    let transport: any LiveTransport
    let key: String
    /// It often decides after Claude gave up on the same request, with the caller already waiting.
    var timeout: Double = 6

    var name: String { "openai" }

    func decide(_ ask: CallDelegateAsk) async throws(CallDelegateFailure) -> CallDecision {
        var body = LiveCall.responses(ask.context)
        body["store"] = .bool(false)
        body["input"] = .array([.object(["role": .string("user"), "content": .string(LiveCallDelegation.input(ask, context: false))])])
        guard let data = try? JSONEncoder().encode(CodexAppServer.JSON.object(body)) else { throw .failed("couldn't encode") }
        let answer: Data
        do throws(CallFailure) { answer = try await transport.respond(data, key: key, timeout: timeout) } catch { throw .failed(error.logName) }
        guard let decision = Self.decision(answer) else { throw .malformed }
        return decision
    }

    /// The response's function call, read as the Live session's own would be; with none, its words, to say.
    static func decision(_ data: Data) -> CallDecision? {
        guard let response = try? JSONDecoder().decode(CodexAppServer.JSON.self, from: data), response["status"]?.string == "completed",
              let output = response["output"]?.array else { return nil }
        if let item = output.first(where: { $0["type"]?.string == "function_call" }) {
            let function = LiveFunctionCall(callID: item["call_id"]?.string ?? "", name: item["name"]?.string ?? "", arguments: item["arguments"]?.string ?? "")
            guard case .success(let decision) = CallDecision.from(function) else { return nil }
            return decision
        }
        let words = output.filter { $0["type"]?.string == "message" }.flatMap { $0["content"]?.array ?? [] }
            .compactMap { $0["type"]?.string == "output_text" ? $0["text"]?.string : nil }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : .say(String(words.prefix(LiveCallDelegation.longestSay)))
    }
}

extension ClaudeCallDelegate {
    /// The app's Claude delegate, when this Mac has a Claude login Side A can run it as; nil sends the call to OpenAI's
    /// delegated model instead.
    @MainActor static func forApp(_ store: AccountStore?) async -> ClaudeCallDelegate? {
        guard let store, !store.isDemo else { return nil }
        do {
            let launch = try JSONDecoder().decode(Launch.self, from: try await store.bridgeOutput(["call-delegate"], timeout: 20))
            let model = "haiku"
            return ClaudeCallDelegate(launch: launch, model: model, stream: ClaudeStream(launch: launch, arguments: arguments(model: model, streaming: true)))
        } catch {
            RemoteLog.shared("call delegate: no Claude login to use (\(error is DecodingError ? "unreadable" : BridgeErrorKind(error).rawValue)); OpenAI decides")
            return nil
        }
    }
}
