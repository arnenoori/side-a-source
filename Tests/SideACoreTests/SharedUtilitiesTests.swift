import Foundation
import SideACore
import SideAProtocol
import Testing

@Test func accountSlugsMatchBridgeCaseFoldingAndASCIIFiltering() {
    let cases = ["Studio Team": "studio-team", "  --Hello__42-- ": "hello-42", "Straße": "strasse",
                 "Été": "t", "Σ": "account", "!!!": "account", "": "account", "WORK": "work"]
    for (name, expected) in cases { #expect(AccountSlug.pinName(name) == expected) }
}

@Test func canonicalJSONPreservesSlashBytesAndSnakeCaseDecoding() throws {
    struct Value: Codable { let aPath: String; let zValue: Int }
    let data = try JSONEncoder.sideACanonical().encode(Value(aPath: "/v1/a", zValue: 2))
    #expect(String(decoding: data, as: UTF8.self) == #"{"aPath":"/v1/a","zValue":2}"#)
    let value = try JSONDecoder.sideASnakeCase().decode(Value.self, from: Data(#"{"a_path":"/v1/a","z_value":2}"#.utf8))
    #expect(value.aPath == "/v1/a" && value.zValue == 2)
}

@Test func privateFilesReplaceWholeContentsAndKeepPrivateModes() throws {
    let folder = try PrivateFiles.makeScratchDirectory(prefix: "sidea-utilities-")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("nested/value")
    try PrivateFiles.writePrivate(Data("first, longer value".utf8), to: file)
    try PrivateFiles.writePrivate(Data("next".utf8), to: file)
    #expect(try Data(contentsOf: file) == Data("next".utf8))
    for (url, expected) in [(folder, 0o700), (file.deletingLastPathComponent(), 0o700), (file, 0o600)] {
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == expected)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["value"])
    #expect(throws: (any Error).self) { try PrivateFiles.writePrivate(Data(), to: folder) }
}

