import Foundation
@testable import SideA
import SideACore
import Testing

private let clock = 100.0

private func joined(_ lhs: SharedPreferences, _ rhs: SharedPreferences) -> SharedPreferences {
    var result = lhs
    result.merge(rhs, now: clock)
    return result
}

@Test func preferencesJoinIsASemilatticeForDistinctReplicaVersions() {
    let rows = [("alex", 90.0, true), ("you", 90, false), ("you", 91, true)]
    var imported = SharedPreferences()
    imported.adopt("shared", .bool(false), at: clock, by: "alex", now: clock)
    let writes = rows.map { author, at, value in
        var file = SharedPreferences()
        file.stamp("shared", .bool(value), by: author, now: at)
        return file
    }
    let versions = [SharedPreferences(), imported] + writes
    for (i, a) in versions.enumerated() {
        #expect(joined(a, a).encoded() == a.encoded(), "\(i)")
        for (j, b) in versions.enumerated() {
            #expect(joined(a, b).encoded() == joined(b, a).encoded(), "\(i), \(j)")
            for (k, c) in versions.enumerated() {
                let left = joined(joined(a, b), c).encoded()
                let right = joined(a, joined(b, c)).encoded()
                #expect(left == right, "\(i), \(j), \(k)")
            }
        }
    }
    #expect(joined(writes[0], writes[1]).entry("shared", now: clock)?.by == "you")
    #expect(joined(imported, writes[0]).entry("shared", now: clock)?.imported == false)
}

@Test func divergentValuesWithTheSameReplicaStampStillCommute() {
    var a = SharedPreferences(), b = SharedPreferences()
    a.stamp("shared", .bool(true), by: "alex", now: clock)
    b.stamp("shared", .bool(false), by: "alex", now: clock)
    let left = joined(a, b).encoded(), right = joined(b, a).encoded()
    #expect(left == right)
}

@MainActor @Test func exportIsAllowlistedAndTheLocalFileRoundTripsUnknownFields() throws {
    let input = Data(#"{"version":1,"future":{"enabled":true},"values":{"privateMacSetting":{"value":"alex","at":1}}}"#.utf8)
    guard case .file(var file) = SharedPreferences.decode(input) else { Issue.record("Could not decode settings"); return }
    let key = KeepAwakeController.enabledKey
    file.stamp(key, .bool(true), by: "alex", now: clock)
    let local = try #require(try JSONSerialization.jsonObject(with: file.encoded()) as? [String: Any])
    #expect(local["future"] != nil && file.entry("privateMacSetting", now: clock)?.value as? String == "alex")
    let wire = file.exported(PreferencesMirror.shared.keys)
    #expect(wire.entry("privateMacSetting", now: clock) == nil)
    #expect(wire.entry(key, now: clock)?.value as? Bool == true)
    #expect(!String(decoding: wire.encoded(), as: UTF8.self).contains("future"))
    for delta in [86_399.0, 86_400, 86_401] {
        var other = SharedPreferences()
        other.stamp(key, .bool(false), by: "you", now: clock + delta)
        let result = joined(file, other)
        #expect(result.entry(key, now: clock)?.value as? Bool == (delta > 86_400))
    }
}
