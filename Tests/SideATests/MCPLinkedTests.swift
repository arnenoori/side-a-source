import CryptoKit
import Foundation
@testable import SideA
import SideAProtocol
import SideARemoteKit
import SwiftUI
import Testing

/// Exercise RemoteClient's request encoding and the signatures the receiving host will check.
/// No saved links, network connection, Keychain items or agent processes.
private struct MCPTransport: Transport {
    let publicKey: String
    let requestID: String

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let data: Data
        switch url.path {
        case "/v1/projects":
            data = try JSONEncoder().encode(ProjectList(projects: [RemoteProject(path: "/work/site", name: "site")]))
        case "/v1/sessions":
            let row = RemoteSession(id: "current", agent: .claude, title: "Work", project: "site", status: .idle,
                                    hosted: "sa-one", abilities: [.type], settings: SessionSettings(mode: .default))
            data = try JSONEncoder().encode(SideAProtocol.SessionList(sessions: [row], finished: [], seq: 1))
        case "/v1/hosted":
            let start = try JSONDecoder().decode(StartHosted.self, from: #require(request.httpBody))
            #expect(start.permissionMode == .default)
            try verify(request, purpose: .settings, subject: ConfirmMessage.subject(start: start))
            data = try JSONEncoder().encode(HostedSession(name: "sa-one", agent: .claude, cwd: start.cwd, project: "site", createdAt: 1))
        case "/v1/sessions/current/reply":
            let reply = try JSONDecoder().decode(RemoteReply.self, from: #require(request.httpBody))
            #expect(reply == RemoteReply(text: "Add tests", submit: .steer))
            try verify(request, purpose: .action, subject: ConfirmMessage.subject(action: .reply, target: "current", body: reply))
            data = try JSONEncoder().encode(ReplyResult(delivery: .typed, sessionID: "current"))
        default: throw URLError(.unsupportedURL)
        }
        return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    private func verify(_ request: URLRequest, purpose: ConfirmPurpose, subject: String) throws {
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == requestID)
        let header = try #require(request.value(forHTTPHeaderField: ConfirmSignature.header))
        let signature = try #require(ConfirmSignature(header: header))
        #expect(signature.signer == .unlock)
        #expect(signature.verify(publicKey: publicKey, macID: "box", deviceID: "here", purpose: purpose, subject: subject, now: Date().timeIntervalSince1970))
    }

    func socket(_ request: URLRequest) -> any SocketConnection {
        preconditionFailure("MCP has no terminal or event sockets.")
    }
}

@MainActor struct MCPLinkedTests {
    @Test(arguments: ["sidea_start", "sidea_send"])
    func signedOperationsOnLinkedComputer(_ tool: String) async throws {
        let key = P256.Signing.PrivateKey()
        let requestID = UUID().uuidString.lowercased()
        let url = try #require(URL(string: "https://example.invalid"))
        let endpoint = Endpoint(macID: "box", baseURL: url, serverKeyHash: "unused", name: "VPS", os: .linux)
        let link = LinkedComputer(id: "box", name: "VPS", endpoint: endpoint, token: "fixture", linked: 1, unlock: key.rawRepresentation, me: "here")
        let transport = MCPTransport(publicKey: key.publicKey.x963Representation.base64URL, requestID: requestID)
        let peer = RemotePeer(link, info: .current, transport: transport)
        let broker = MCPBroker { [.init(id: "box", name: "VPS", key: MCPAccess.key(link), access: .control, host: .linked(peer))] }
        var args = ["tool": tool, "requestId": requestID, "computer": "box"]
        let fields = tool == "sidea_start" ? ["project": "/work/site", "agent": "claude", "prompt": "Check this"]
            : ["thread": "sa-one", "sessionId": "current", "text": "Add tests"]
        args.merge(fields) { _, value in value }
        let command = String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
        let response = await broker.answer(command)
        #expect(response.contains("sa-one"))
        #expect(!response.contains("fixture"))
    }

    @Test func demoSettingsKeepTheBrokerOff() async {
        let store = AccountStore.forTest()
        let host = NSHostingView(rootView: SessionsSettings(store: store))
        host.frame = NSRect(x: 0, y: 0, width: 580, height: 520)
        host.layoutSubtreeIfNeeded()
        #expect(SettingsEntry.matching("MCP").first?.row == .mcpAccess)
        let broker = MCPBroker.forApp(store)
        #expect(await broker.answer(#"{"tool":"sidea_computers"}"#).contains("error"))
    }
}
