import Foundation
import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

@MainActor
final class TrackDTests: XCTestCase {
    private final class Mac: Transport, @unchecked Sendable {
        nonisolated deinit {}
        let respond: @MainActor @Sendable (URLRequest) async throws -> Data
        init(_ respond: @escaping @MainActor @Sendable (URLRequest) async throws -> Data) { self.respond = respond }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let body = try await respond(request)
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            return (body, response)
        }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("Unexpected socket") }
    }

    private func live(_ transport: Mac, sign: @escaping (DeviceKeys.Signer, ConfirmPurpose, String, String) async -> String? = { _, _, _, _ in "signed" }) throws -> (LiveLink, MacTools) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outbox = try Outbox(file: folder.appendingPathComponent("outbox.sqlite"))
        let url = try XCTUnwrap(URL(string: "https://mac.invalid"))
        let paired = PairedMac(endpoint: Endpoint(macID: "track-d", baseURL: url, serverKeyHash: "pin", name: "Studio"), deviceID: "device", deviceName: "Phone")
        let link = LiveLink(mac: paired, outbox: outbox, transport: transport)
        let tools = MacTools(.live(.init(engine: link.engine, paired: paired, outbox: outbox, sign: sign)))
        addTeardownBlock { @MainActor in
            link.stop()
            do { try FileManager.default.removeItem(at: folder) } catch { XCTFail(error.localizedDescription) }
        }
        return (link, tools)
    }

    @MainActor private final class Gate {
        nonisolated deinit {}
        var waiting: CheckedContinuation<Void, Never>?
        var opened = false
        func wait() async {
            guard !opened else { return }
            await withCheckedContinuation { waiting = $0 }
        }
        func open() { opened = true; waiting?.resume(); waiting = nil }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition never became true")
    }

    func testOptionsAndModelsCoalesceAndModelsRespectTheirTTL() async throws {
        let options = Gate(), models = Gate()
        var optionsReads = 0, modelReads = 0
        let (_, tools) = try live(Mac { request in
            if request.url?.path == "/v1/options" {
                optionsReads += 1
                await options.wait()
                return try JSONEncoder().encode(OptionsList(agents: []))
            }
            modelReads += 1
            await models.wait()
            return try JSONEncoder().encode(ModelList(agent: .claude, models: []))
        })
        tools.take([.options])
        var secondStarted = false
        let first = Task { await tools.loadOptions() }
        let second = Task {
            secondStarted = true
            await tools.loadOptions()
            XCTAssertNotNil(tools.options)
        }
        defer { options.open(); models.open(); first.cancel(); second.cancel() }
        try await eventually { secondStarted && options.waiting != nil }
        XCTAssertEqual(optionsReads, 1)
        options.open()
        await first.value; await second.value
        let session = RemoteSession(id: "session", agent: .claude, title: "Session", project: "Project", status: .idle)
        secondStarted = false
        let one = Task { await tools.loadModels(for: session) }
        let two = Task {
            secondStarted = true
            await tools.loadModels(for: session)
            XCTAssertNotNil(tools.sessionModels[session.id])
        }
        try await eventually { secondStarted && models.waiting != nil }
        XCTAssertEqual(modelReads, 1)
        models.open()
        await one.value; await two.value
        await tools.loadModels(for: session)
        XCTAssertEqual(modelReads, 1)
        tools.modelsAt[session.agent.rawValue + ":" + session.id] = .distantPast
        await tools.loadModels(for: session)
        XCTAssertEqual(modelReads, 2)
    }

    func testStoppingAnOldLinkKeepsTheReplacementPushObserver() throws {
        let transport = Mac { _ in throw URLError(.notConnectedToInternet) }
        let (first, _) = try live(transport)
        let (replacement, _) = try live(transport)
        let one = AppModel.demo(), two = AppModel.demo()
        first.attach(one)
        replacement.attach(two)
        XCTAssertNotNil(PushRegistrar.shared.observers["track-d"])
        first.stop()
        XCTAssertNotNil(PushRegistrar.shared.observers["track-d"])
        replacement.stop()
        XCTAssertNil(PushRegistrar.shared.observers["track-d"])
    }

    func testHistoryPinRenameAndArchiveRollBackAfterFailure() async throws {
        var tools: MacTools?
        let row = PastSession(id: "conversation", agent: .claude, title: "Before", project: "Project", lastAt: 1)
        var seen: [PastSession] = []
        let (_, store) = try live(Mac { _ in
            if let optimistic = tools?.past.rows[row.id] { seen.append(optimistic) }
            throw URLError(.notConnectedToInternet)
        })
        tools = store
        store.past.finish(HistoryPage(sessions: [row]))
        let list = HistoryList(tools: store, archived: false, demo: nil)
        for change in [HistoryChange(pinned: true), HistoryChange(title: "After"), HistoryChange(archived: true)] {
            do { _ = try await list.change(row, change); XCTFail("Expected refusal") } catch {}
            XCTAssertEqual(list.sessions, [row])
            XCTAssertEqual(store.past.page?.sessions, [row])
            XCTAssertNil(store.past.renames[row.id])
        }
        XCTAssertTrue(seen[0].isPinned)
        XCTAssertEqual(seen[1].title, "After")
        XCTAssertTrue(seen[2].isArchived)
    }

    func testSessionSettingsAreOptimisticDuringSigningAndRollBackOnCancellation() async throws {
        var tools: MacTools?
        var observed: SessionSettings?
        let (_, store) = try live(Mac { _ in XCTFail("Cancelled changes must not send"); return Data() }, sign: { _, _, _, _ in
            observed = tools?.changed["session"]
            return nil
        })
        tools = store
        let session = RemoteSession(id: "session", agent: .claude, title: "Session", project: "Project", status: .idle)
        do {
            _ = try await store.change(session, SettingsChange(model: "model", effort: .high, mode: .plan, fast: true), title: "Model")
            XCTFail("Expected cancellation")
        } catch {}
        XCTAssertEqual(observed, SessionSettings(model: "model", effort: .high, mode: .plan, fast: true))
        XCTAssertNil(store.changed[session.id])
    }

    func testAutopilotRollsBackAfterCancelledFaceID() async throws {
        var tools: MacTools?
        var seen = false
        let (_, store) = try live(Mac { _ in XCTFail("Cancelled toggle must not send"); return Data() }, sign: { _, _, _, _ in
            seen = tools?.autopilot?.enabled == true
            return nil
        })
        tools = store
        store.autopilot = AutopilotState(enabled: false)
        do { try await store.setAutopilot(true); XCTFail("Expected cancellation") } catch {}
        XCTAssertEqual(seen, true)
        XCTAssertEqual(store.autopilot?.enabled, false)
    }

    func testHistorySearchUsesCachedQueriesAndClearsTheOldResultsOnFailure() async throws {
        var reads = 0
        let row = PastSession(id: "found", agent: .claude, title: "Found", project: "Project")
        let (_, tools) = try live(Mac { request in
            reads += 1
            if request.url?.query?.contains("missing") == true { throw URLError(.notConnectedToInternet) }
            return try JSONEncoder().encode(SearchResults(results: [row]))
        })
        let search = HistorySearch(tools: tools, demo: nil)
        await search.search("found")
        await search.search("")
        XCTAssertTrue(search.results.isEmpty)
        await search.search("found")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(search.results, [row])
        await search.search("missing")
        XCTAssertTrue(search.results.isEmpty)
        XCTAssertNotNil(search.error)
    }
}
