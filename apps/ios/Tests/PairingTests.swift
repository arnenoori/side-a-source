import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

@MainActor
final class PairingTests: XCTestCase {
    func testAPairingSavedBeforeHostsSaidIsAMacAndKeepsItsKindThroughAHello() throws {
        let old = Endpoint(macID: "m", baseURL: try XCTUnwrap(URL(string: "https://100.1.2.3:47800")), serverKeyHash: "k", name: "Studio")
        XCTAssertNil(old.os)
        XCTAssertEqual(old.kind, .macos)
        let saved = try JSONEncoder().encode(old)
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: saved), old)
        XCTAssertEqual(old.updated(os: nil), old)
        let linux = old.updated(os: .linux)
        XCTAssertEqual(linux.kind, .linux)
        XCTAssertEqual(linux.updated(os: nil).kind, .linux)
        XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(linux)).os, .linux)
        XCTAssertEqual(linux.updated(with: Endpoints(tailnet: "100.9.9.9:47800")).os, .linux)
    }
}
