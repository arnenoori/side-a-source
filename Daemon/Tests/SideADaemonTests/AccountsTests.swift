import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

/// The usage endpoint, answering what the test says and counting who asked.
private final class Endpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String] = []
    private var status = 200, percent = 10.0, headers: [String: String] = [:], offline = false

    func answer(_ status: Int, percent: Double = 10, headers: [String: String] = [:]) {
        lock.withLock { self.status = status; self.percent = percent; self.headers = headers; offline = false }
    }
    func goOffline() { lock.withLock { offline = true } }
    var asked: Int { lock.withLock { tokens.count } }
    var lastToken: String? { lock.withLock { tokens.last } }

    var reader: UsageReader {
        var reader = UsageReader()
        reader.fetch = { request in try self.respond(request) }
        return reader
    }

    private func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        try lock.withLock {
            tokens.append(String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7)))
            if offline { throw URLError(.notConnectedToInternet) }
            let body = Data(#"{"five_hour": {"utilization": \#(percent), "resets_at": 4102444800}}"#.utf8)
            let response = HTTPURLResponse(url: request.url ?? UsageReader().url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            return (body, try #require(response))
        }
    }
}

private struct Home {
    let state: URL
    let book: AccountBook
    let account: StoredAccount
    let endpoint = Endpoint()

    init() throws {
        state = try temporaryDirectory("ac")
        book = AccountBook(state: state, home: state)
        let folder = state.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        account = try book.adopt("Work", directory: folder.path)
    }

    /// The login file as Claude Code writes it: an access token for some hours, and the refresh token it renews that with.
    func signIn(_ token: String, expires: Double, refresh: String? = "refresh", refreshExpires: Double? = nil) throws {
        var oauth: [String: Any] = ["accessToken": token, "expiresAt": expires * 1000]
        if let refresh { oauth["refreshToken"] = refresh }
        if let refreshExpires { oauth["refreshTokenExpiresAt"] = refreshExpires * 1000 }
        try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
            .write(to: URL(fileURLWithPath: account.configDir).appendingPathComponent(".credentials.json"), options: .atomic)
    }

    func service() -> AccountsService { AccountsService(book: book, reader: endpoint.reader) }
    func cleanUp() { try? FileManager.default.removeItem(at: state) }
}

private let start = 1_800_000_000.0
private let hour = 3600.0

@Test func whatTheAccountBookWritesIsTheUsersAlone() throws {
    let home = try Home()
    defer { home.cleanUp() }
    for file in [home.book.file, home.book.foldersFile] {
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600, "\(file.lastPathComponent)")
    }
}

/// The report this came from: "sign in" on the phone that never went away. The access token lasts hours and only a session
/// renews it, but the phone was told the login had ended and wouldn't start a session on it.
@Test func anAccountNobodyUsedForADayCanStillStartTheSessionThatRenewsIt() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + 8 * hour)
    let service = home.service()
    #expect(try #require(await service.list(now: start).first).usage?.fiveHour?.percent == 10)

    let idle = try #require(await service.list(now: start + 24 * hour).first)
    #expect(idle.issue == nil && idle.ready, "\(String(describing: idle.issue))")
    #expect(idle.usage?.stale == true && idle.readAt == start)
    #expect(home.endpoint.asked == 1, "an expired token is not sent")

    // The session renewed it: read at once, not at the next turn.
    home.endpoint.answer(200, percent: 42)
    try home.signIn("two", expires: start + 32 * hour)
    let renewed = try #require(await service.list(now: start + 24 * hour + 5).first)
    #expect(renewed.usage?.fiveHour?.percent == 42 && renewed.usage?.stale == false && home.endpoint.lastToken == "two")
}

@Test func aLoginClaudeCodeCannotRenewAsksForASignIn() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    let service = home.service()
    #expect(await service.list(now: start).first?.issue?.kind == .signedOut)
    try home.signIn("one", expires: start - hour, refresh: nil)
    #expect(await service.list(now: start).first?.issue?.kind == .signIn)
    try home.signIn("one", expires: start - hour, refreshExpires: start - 60)
    let ended = try #require(await service.list(now: start).first)
    #expect(ended.issue?.kind == .signIn && !ended.ready)
}

/// The endpoint answers 429 to a login read every minute or two, and goes on doing so while it is asked at that rate.
@Test func aRateLimitedAccountIsLeftAloneAndKeepsItsReading() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + 100 * hour)
    let service = home.service()
    _ = await service.list(now: start)
    for second in stride(from: 15.0, to: 180, by: 15) { _ = await service.list(now: start + second) }
    #expect(home.endpoint.asked == 1, "no more than once in three minutes")

    home.endpoint.answer(429)
    let limited = try #require(await service.list(now: start + 180).first)
    #expect(limited.issue == nil && limited.ready && limited.usage?.fiveHour?.percent == 10 && limited.readAt == start)
    for second in stride(from: 195.0, to: 780, by: 15) { _ = await service.list(refresh: true, now: start + second) }
    #expect(home.endpoint.asked == 2, "not asked again for ten minutes, by a pull to refresh either")
    home.endpoint.answer(200, percent: 60)
    #expect(await service.list(now: start + 780).first?.usage?.fiveHour?.percent == 60)
}

@Test func aRefusedLoginSaysSoUntilSomebodySignsInAgain() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + 100 * hour)
    home.endpoint.answer(401)
    let service = home.service()
    for second in stride(from: 0.0, to: 900, by: 15) {
        let account = try #require(await service.list(now: start + second).first)
        #expect(account.issue?.kind == .signIn && !account.ready, "after \(second) s")
    }
    #expect(home.endpoint.asked == 1)
    home.endpoint.answer(200)
    try home.signIn("two", expires: start + 100 * hour)
    let back = try #require(await service.list(now: start + 900).first)
    #expect(back.issue == nil && back.ready && back.usage?.stale == false)
}

/// Nothing but a new login takes a refusal back: not the token running out, nor a later try that got no answer.
@Test(arguments: [200, 503, 429]) func aRefusalOutlivesItsTokenAndAFailedRetry(later: Int) async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + hour)
    home.endpoint.answer(401)
    let service = home.service()
    #expect(await service.list(now: start).first?.issue?.kind == .signIn)
    home.endpoint.answer(later)
    // Asked again after half an hour, unless the token is over by then.
    for time in later == 200 ? [2 * hour] : [hour / 2, 2 * hour] {
        let account = try #require(await service.list(now: start + time).first)
        #expect(account.issue?.kind == .signIn && !account.ready, "\(time)")
    }
}

/// The login was renewed by this computer's slow clock: over by the endpoint's, and answered all the same.
@Test func aReadingTakenWithASlowClockIsNotOld() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + 8 * hour)
    home.endpoint.answer(200, percent: 42, headers: ["Date": "Fri, 15 Jan 2027 18:00:00 GMT"]) // start + 10 h
    let account = try #require(await home.service().list(now: start).first)
    #expect(account.usage?.fiveHour?.percent == 42 && account.usage?.stale == false && account.issue == nil)
}

@Test func anAccountStaysUsableWhileTheNetworkIsAway() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + 100 * hour)
    let service = home.service()
    _ = await service.list(now: start)
    home.endpoint.goOffline()
    for second in [180.0, 195, 210] {
        let away = try #require(await service.list(now: start + second).first)
        #expect(away.issue?.kind == .offline && away.ready && away.usage?.stale == true, "after \(second) s")
    }
    home.endpoint.answer(200, percent: 20)
    let back = try #require(await service.list(now: start + 240).first)
    #expect(back.issue == nil && back.usage?.fiveHour?.percent == 20)
}

/// WSL's clock falls behind while the PC sleeps, and is set right again some time after it wakes.
@Test func aClockThatIsWrongDoesNotStopTheReadingsOrEndTheSignIn() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    let service = home.service()
    try home.signIn("one", expires: start + 8 * hour)
    // It runs ten hours behind: the token looks good here and is over there.
    home.endpoint.answer(401, headers: ["Date": "Fri, 15 Jan 2027 18:00:00 GMT"]) // start + 10 h
    let behind = try #require(await service.list(now: start).first)
    #expect(behind.issue == nil && behind.ready, "\(String(describing: behind.issue))")
    try home.signIn("two", expires: start + 18 * hour)
    home.endpoint.answer(200, headers: ["Date": "Fri, 15 Jan 2027 18:00:05 GMT"])
    #expect(await service.list(now: start + 5).first?.readAt == start + 10 * hour + 5, "when it was read, by a clock that is right")
    // Set right, and then set back a little: neither waits for the other clock's time to come round.
    home.endpoint.answer(200, percent: 30, headers: ["Date": "Fri, 15 Jan 2027 18:03:20 GMT"])
    #expect(await service.list(now: start + 10 * hour + 200).first?.usage?.fiveHour?.percent == 30)
    home.endpoint.answer(200, percent: 35)
    #expect(await service.list(now: start + 10 * hour).first?.usage?.fiveHour?.percent == 35)
}

private func events(_ service: AccountsService, refresh: Bool = false, now: Double) async -> [ServerEvent] {
    let (stream, record) = AsyncStream<ServerEvent>.makeStream()
    await service.publish(refresh: refresh, now: now) { record.yield($0) }
    record.finish()
    return await stream.reduce(into: []) { $0.append($1) }
}

@Test func aPhoneIsToldOfAReadingOnceAndOfAnAccountThatWent() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: start + 100 * hour)
    let service = home.service()
    #expect(await events(service, now: start).count == 1)
    #expect(await events(service, now: start + 15).isEmpty)
    home.endpoint.answer(200, percent: 33)
    guard case .usageUpdate(let accounts)? = await events(service, refresh: true, now: start + 61).first else { Issue.record("no usage.update"); return }
    #expect(accounts.first?.usage?.fiveHour?.percent == 33)
    try home.book.remove("Work")
    guard case .accountRemove(let id)? = await events(service, now: start + 75).first else { Issue.record("no account.remove"); return }
    #expect(id == home.account.id)
}

/// The phone takes a refreshed list only when its `seq` is past what it holds (`Reconciler.fresher`), so a reading that
/// went out in the list alone was thrown away. And a phone that connects waits for no reading.
@Test func pullingToRefreshRecordsTheReadingAndConnectingWaitsForNone() async throws {
    let home = try Home()
    defer { home.cleanUp() }
    try home.signIn("one", expires: Date().timeIntervalSince1970 + 100 * hour)
    let (gate, open) = AsyncStream<Void>.makeStream()
    var reader = home.endpoint.reader
    let fetch = reader.fetch
    reader.fetch = { request in
        for await _ in gate { break }
        return try await fetch(request)
    }
    let service = AccountsService(book: home.book, reader: reader)
    try await withDaemon(services: AccountServices(accounts: service)) { daemon, _ in
        let token = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash).token
        let connection = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        let state = try await connection.request("GET", "/v1/state", headers: ["Authorization": "Bearer \(token)"]).json(StateSnapshot.self)
        #expect(state.accounts.map(\.name) == ["Work"] && state.accounts.first?.usage == nil)
        open.finish()
        #expect(await eventually { await service.current().first?.usage != nil })
        #expect(await eventually { await daemon.hub.seq > state.seq })
        let list = try await connection.request("GET", "/v1/accounts", headers: ["Authorization": "Bearer \(token)"]).json(AccountList.self)
        #expect(list.accounts.first?.usage != nil && list.seq > state.seq)
        await connection.close()
    }
}

/// A connection that was good before the PC slept: it takes the request and never answers.
@Test func anEndpointThatNeverAnswersIsGivenUpOn() async throws {
    let listener = try SilentListener()
    defer { listener.close() }
    var reader = UsageReader(url: try #require(URL(string: "http://127.0.0.1:\(listener.port)/usage")))
    reader.timeout = 1
    let began = ContinuousClock.now
    let reading = await reader.read(token: "one", tier: nil, subscription: nil)
    guard case .failure(.offline) = reading.result else { Issue.record("\(reading)"); return }
    #expect(ContinuousClock.now - began < .seconds(10))
}

/// Accepts connections (the kernel does, from the backlog) and says nothing.
private final class SilentListener {
    let descriptor: Int32
    let port: Int

    init() throws {
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        descriptor = socket(AF_INET, stream, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let descriptor = descriptor
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { _ = Foundation.close(descriptor) }
}
