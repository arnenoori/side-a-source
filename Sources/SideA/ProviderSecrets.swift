import Foundation
import LocalAuthentication
import os
import Security
import SideACore

protocol ProviderSecretStore: ProviderSecretResolver {
    func set(_ value: String, for ref: String) throws
    func delete(ref: String) throws
    func removeAll() throws
}

struct KeychainProviderSecretResolver: ProviderSecretStore {
    static let service = "Side A provider secret"

    func set(_ value: String, for ref: String) throws {
        let item = query(ref)
        let data = Data(value.utf8)
        let status = SecItemUpdate(item as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = item
            add[kSecValueData] = data
            add[kSecAttrLabel] = Self.service
            try check(SecItemAdd(add as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    func secret(for ref: String) throws -> String? {
        var item = query(ref)
        item[kSecReturnData] = true
        item[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw Failure(status: errSecDecode)
        }
        return value
    }

    func delete(ref: String) throws { try delete(query(ref)) }
    func removeAll() throws { try delete(query(nil)) }

    private func delete(_ item: [CFString: Any]) throws {
        let status = SecItemDelete(item as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func query(_ ref: String?) -> [CFString: Any] {
        // The Developer ID app's other passwords also use the login Keychain and its default app ACL.
        let context = LAContext()
        context.interactionNotAllowed = true
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service,
                                       kSecUseAuthenticationContext: context]
        query[kSecAttrAccount] = ref
        return query
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw Failure(status: status) }
    }

    private struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The provider secret could not be accessed in Keychain (\(status))." }
    }
}

final class MemoryProviderSecrets: ProviderSecretStore {
    private let values = OSAllocatedUnfairLock(initialState: [String: String]())

    func set(_ value: String, for ref: String) { values.withLock { $0[ref] = value } }
    func secret(for ref: String) -> String? { values.withLock { $0[ref] } }
    func delete(ref: String) { values.withLock { $0[ref] = nil } }
    func removeAll() { values.withLock { $0.removeAll() } }
}
