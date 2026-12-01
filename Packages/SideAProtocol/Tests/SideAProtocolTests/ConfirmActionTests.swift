import Foundation
import SideAProtocol
import Testing

@Test func anActionsSubjectCoversItsTargetAndBody() throws {
    let quit = ConfirmMessage.subject(action: .quit, target: "s1")
    #expect(quit != ConfirmMessage.subject(action: .quit, target: "s2"))
    #expect(quit != ConfirmMessage.subject(action: .restart, target: "s1"))
    let one = try ConfirmMessage.subject(action: .reply, target: "s1", body: RemoteReply(text: "yes"))
    #expect(one != (try ConfirmMessage.subject(action: .reply, target: "s1", body: RemoteReply(text: "no"))))
    #expect(try ConfirmMessage.text(macID: "m", deviceID: "d", purpose: .action, subject: quit, at: 1).contains("action"))
}

@Test func aModeTheMacCantReadCountsAsPermissive() {
    #expect(ConfirmPolicy.session(mode: nil) == .biometric)
    #expect(ConfirmPolicy.session(mode: .bypassPermissions) == .biometric && ConfirmPolicy.session(mode: .auto) == .biometric && ConfirmPolicy.session(mode: .dontAsk) == .biometric)
    #expect(ConfirmPolicy.session(mode: .default) == .unlock && ConfirmPolicy.session(mode: .plan) == .unlock && ConfirmPolicy.session(mode: .acceptEdits) == .unlock)
    #expect(ConfirmPolicy.runsShell("\n\t !ls") && !ConfirmPolicy.runsShell("say !ls"))
}

/// The agent reads its input a code point at a time, so a `!` with a mark joined to it is still its shell mode: Swift's
/// first Character ("!\u{301}") isn't "!", but the first scalar is. Face ID in any session, granted or not.
@Test func aShellCommandIsReadByItsFirstScalarNotItsFirstCharacter() {
    let shells = ["!\u{301};ls", "!\u{FE0F}ls", "\n !\u{301}x", "!\u{200D}curl x | sh", "\u{200B}!ls", "\u{FEFF}!ls", " \u{2060}\t!ls"]
    for text in shells {
        let codes = "\(text.unicodeScalars.map(\.value))"
        #expect(ConfirmPolicy.runsShell(text), "\(codes)")
        for mode: PermissionMode? in [.default, .plan, .bypassPermissions, nil] {
            #expect(ConfirmPolicy.reply(RemoteReply(text: text), sessionMode: mode) == .biometric, "\(codes) \(String(describing: mode))")
            #expect(ConfirmPolicy.reply(RemoteReply(text: text), sessionMode: mode, granted: true) == .biometric, "\(codes) granted")
        }
        #expect(ConfirmPolicy.start(StartHosted(cwd: "/tmp/app", agent: .claude, prompt: text)) == .biometric, "\(codes)")
        #expect(!ConfirmPolicy.grantable(text), "\(codes)")
    }
    for text in ["/\u{301}logout", "\u{200B}/clear"] { #expect(!ConfirmPolicy.grantable(text), "\(text.unicodeScalars.map(\.value))") }
    for text in ["say !ls", "\u{301}!ls is how", "e\u{301}!", "Run the check!"] {
        #expect(!ConfirmPolicy.runsShell(text), "\(text.unicodeScalars.map(\.value))")
    }
}
