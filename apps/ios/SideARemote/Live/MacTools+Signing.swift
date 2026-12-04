import SideAProtocol
import SideARemoteKit

extension MacTools {
    func withClient<T>(reaching: Bool = false, _ call: (RemoteClient) async throws -> T) async throws -> T {
        let client = try await client()
        if reaching { return try await client.reaching { try await call(client) } }
        return try await call(client)
    }

    func withSignedClient<T>(reaching: Bool = false, _ call: (RemoteClient) async throws -> T) async throws -> T {
        try await signed { try await withClient(reaching: reaching, call) }
    }

    func withFaceID<T>(_ purpose: ConfirmPurpose, subject: String, reason: String, fresh: Bool = false,
                       _ call: (String) async throws -> T) async throws -> T {
        let confirm = try await faceID(purpose, subject: subject, reason: reason, fresh: fresh)
        return try await signed { try await call(confirm) }
    }

    func withFaceID<T>(_ purpose: ConfirmPurpose, subject: String, reason: String, fresh: Bool = false, reaching: Bool = false,
                       _ call: (RemoteClient, String) async throws -> T) async throws -> T {
        try await withFaceID(purpose, subject: subject, reason: reason, fresh: fresh) { confirm in
            try await withClient(reaching: reaching) { try await call($0, confirm) }
        }
    }
}
