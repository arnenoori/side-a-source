import Foundation
@testable import SideA
import Testing

private func temporary() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("sidea-idem-\(UUID().uuidString)/idempotency.sqlite")
}

@Test func aDoneRecordReplaysAfterARelaunchAndAStartedOneIsUnknown() async {
    let url = temporary()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let body = Data(#"{"answer":{"kind":"allow"}}"#.utf8), base = Date().timeIntervalSince1970
    do {
        let store = IdempotencyStore(url: url)
        #expect(await store.begin(device: "d1", key: "done", method: "POST", path: "/v1/requests/r/answer", body: body, now: base) == .run)
        #expect(await store.begin(device: "d1", key: "done", method: "POST", path: "/v1/requests/r/answer", body: body, now: base) == .running)
        await store.finish(device: "d1", key: "done", status: 200, contentType: "application/json", body: Data("{}".utf8))
        #expect(await store.begin(device: "d1", key: "crashed", method: "POST", path: "/v1/sessions/s/reply", body: body, now: base) == .run)
        #expect(await store.begin(device: "d1", key: "busy", method: "POST", path: "/v1/x", body: body, now: base) == .run)
        await store.finish(device: "d1", key: "busy", status: 503, contentType: nil, body: Data())
    }
    let again = IdempotencyStore(url: url)
    #expect(await again.begin(device: "d1", key: "done", method: "POST", path: "/v1/requests/r/answer", body: body, now: base + 1)
            == .replay(status: 200, contentType: "application/json", body: Data("{}".utf8)))
    #expect(await again.begin(device: "d1", key: "crashed", method: "POST", path: "/v1/sessions/s/reply", body: body, now: base + 1) == .unknown)
    #expect(await again.begin(device: "d1", key: "busy", method: "POST", path: "/v1/x", body: body, now: base + 1) == .run)
    #expect(await again.begin(device: "d1", key: "done", method: "POST", path: "/v1/requests/r/answer", body: Data("x".utf8), now: base + 1) == .mismatch)
    #expect(await again.begin(device: "d1", key: "done", method: "DELETE", path: "/v1/requests/r/answer", body: body, now: base + 1) == .mismatch)
    #expect(await again.begin(device: "d2", key: "done", method: "POST", path: "/v1/requests/r/answer", body: body, now: base + 1) == .run)
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    #expect((attributes?[.posixPermissions] as? Int) == 0o600)
}

@Test func recordsAreTrimmedToADayAndAThousandPerDevice() async {
    let store = IdempotencyStore(url: nil)
    for i in 0..<1_003 {
        _ = await store.begin(device: "d", key: "\(i)", method: "POST", path: "/p", body: Data(), now: Double(i))
        await store.finish(device: "d", key: "\(i)", status: 200, contentType: nil, body: Data())
    }
    #expect(await store.count("d") <= 1_031)
    await store.trim(now: 1_004)
    #expect(await store.count("d") == 1_000)
    #expect(await store.begin(device: "d", key: "0", method: "POST", path: "/p", body: Data(), now: 1_004) == .run)
    await store.trim(now: 1_002 + 86_401)
    #expect(await store.count("d") == 1)
    await store.forget(device: "d")
    #expect(await store.count("d") == 0)
}

@Test func nothingRunsUnrecorded() async throws {
    let url = temporary()
    let folder = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("taken"), withIntermediateDirectories: true)
    let unopened = IdempotencyStore(url: folder.appendingPathComponent("taken"))
    #expect(await unopened.begin(device: "d1", key: "k", method: "POST", path: "/v1/x", body: Data(), now: 1) == .unavailable)
    _ = IdempotencyStore(url: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
    let readOnly = IdempotencyStore(url: url)
    #expect(await readOnly.begin(device: "d1", key: "k", method: "POST", path: "/v1/x", body: Data(), now: 1) == .unavailable)
}

private func refusal(_ code: String, reason: String? = nil) -> Data {
    var error: [String: Any] = ["code": code, "message": "no"]
    if let reason { error["details"] = ["reason": reason] }
    return try! JSONSerialization.data(withJSONObject: ["error": error])
}

@Test func aRefusalAProofCouldChangeIsNotReplayed() async {
    let store = IdempotencyStore(url: nil)
    let body = Data("{}".utf8)
    let begin = { await store.begin(device: "d", key: "r:allow", method: "POST", path: "/p", body: body, now: 1) }
    for (status, refused) in [(409, refusal("gate_changed")), (422, refusal("invalid_answer", reason: "needs_confirm"))] {
        #expect(await begin() == .run)
        await store.finish(device: "d", key: "r:allow", status: status, contentType: "application/json", body: refused)
    }
    #expect(await begin() == .run)
    await store.finish(device: "d", key: "r:allow", status: 200, contentType: "application/json", body: body)
    #expect(await begin() == .replay(status: 200, contentType: "application/json", body: body))
}

@Test func aRefusalNoProofCanChangeIsStillReplayed() async {
    let store = IdempotencyStore(url: nil)
    for (n, (status, refused)) in [(409, refusal("already_resolved")), (409, refusal("turn_changed")), (422, refusal("invalid_answer", reason: "unknown_option"))].enumerated() {
        #expect(await store.begin(device: "d", key: "\(n)", method: "POST", path: "/p", body: Data(), now: 1) == .run)
        await store.finish(device: "d", key: "\(n)", status: status, contentType: nil, body: refused)
        #expect(await store.begin(device: "d", key: "\(n)", method: "POST", path: "/p", body: Data(), now: 1) == .replay(status: status, contentType: nil, body: refused))
    }
}

@Test func aDurableRecordSurvivesRepeatedConnectionReopens() async {
    let url = temporary()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let base = Date().timeIntervalSince1970
    let store = IdempotencyStore(url: url)
    #expect(await store.begin(device: "d", key: "done", method: "POST", path: "/p", body: Data(), now: base) == .run)
    await store.finish(device: "d", key: "done", status: 204, contentType: nil, body: Data())
    for _ in 0..<32 {
        let reopened = IdempotencyStore(url: url)
        #expect(await reopened.begin(device: "d", key: "done", method: "POST", path: "/p", body: Data(), now: base) == .replay(status: 204, contentType: nil, body: Data()))
    }
}
