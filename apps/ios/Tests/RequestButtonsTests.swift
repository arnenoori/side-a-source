import CoreText
import SideAProtocol
import UIKit
import XCTest
@testable import SideARemote

/// One decision model for the row, the transcript's card, the call's card and the sheet: what each offers, in which
/// slot, with which words, and what each sends.
@MainActor
final class RequestButtonsTests: XCTestCase {
    private let project = RemoteSuggestion(id: "p", title: "Always allow Bash(swift test:*) in this project", scope: .saved)
    private let session = RemoteSuggestion(id: "s", title: "Always allow Bash(swift test:*) for this session", scope: .session)

    private func request(_ action: IslandAction = .command("swift test"), gate: AllowGate? = nil, risk: IslandRisk = .normal,
                         answers: Set<AnswerKind> = [.allow, .always, .deny], suggestions: [RemoteSuggestion] = [],
                         modes: [PermissionMode]? = nil, truncated: Bool = false) -> RemoteRequest {
        RemoteRequest(id: "r", sessionID: "s", agent: .claude, tool: "Bash", action: action, risk: risk, suggestions: suggestions,
                      answers: answers, title: "t", arrivedAt: 0, truncated: truncated, gate: gate, modes: modes)
    }

    private let surfaces: [RequestSurface] = [.row, .card(whole: true), .card(whole: false), .sheet(cut: false), .sheet(cut: true)]

    func testDenyLeadsAndTheWayAheadTrailsOnEverySurface() {
        let plain = request(suggestions: [project, session])
        for surface in surfaces { XCTAssertEqual(plain.choices(on: surface).leading, .deny, "\(surface)") }
        XCTAssertEqual(plain.choices(on: .row).trailing, .allow)
        XCTAssertEqual(plain.choices(on: .card(whole: true)).trailing, .allow)
        XCTAssertEqual(plain.choices(on: .sheet(cut: false)).trailing, .allow)
    }

    func testEverySurfaceUsesTheSameWords() {
        XCTAssertEqual(RequestButton.allow.title, "Allow")
        XCTAssertEqual(RequestButton.allowFaceID.title, "Allow")
        XCTAssertEqual(RequestButton.deny.title, "Deny")
        XCTAssertEqual(RequestButton.review.title, "Review")
        XCTAssertEqual(RequestButton.reviewPlan.title, "Review Plan")
        XCTAssertEqual(RequestButton.allowMode(.acceptEdits).title, "Allow + Accept Edits")
        // The rules read in parallel: where each holds, over the same rule.
        XCTAssertEqual(RequestButton.sessionRule(session).title, "For This Session")
        XCTAssertEqual(RequestButton.always(project).title, "In This Project")
        XCTAssertEqual(RequestButton.sessionRule(session).subtitle, "swift test *")
        XCTAssertEqual(RequestButton.always(project).subtitle, "swift test *")
        XCTAssertNil(RequestButton.allowMode(.acceptEdits).subtitle)
        XCTAssertEqual(RequestButton.keepPlanning.title, "Keep Planning")
        XCTAssertEqual(RequestButton.approve.title, "Approve")
        XCTAssertEqual(RequestButton.approveAcceptEdits.title, "Approve + Accept Edits")
        XCTAssertEqual(request(answers: [.allow, .allowMode, .deny], modes: [.acceptEdits]).switchTitle, "Allow + Accept Edits")
    }

    func testAllowsOtherAnswersSitBehindItsChevronOnTheCardAndInTheSheetNeverOnARow() {
        let plain = request(suggestions: [project, session])
        XCTAssertEqual(plain.choices(on: .card(whole: true)).more, [.sessionRule(session), .always(project)])
        XCTAssertEqual(plain.choices(on: .sheet(cut: false)).more, [.sessionRule(session), .always(project)])
        XCTAssertEqual(plain.choices(on: .row).more, [])

        let edit = request(.edit(path: "/a.swift", removed: "x", added: "y"), answers: [.allow, .allowMode, .deny], modes: [.acceptEdits])
        XCTAssertEqual(edit.choices(on: .card(whole: true)).more, [.allowMode(.acceptEdits)])
        XCTAssertEqual(edit.choices(on: .sheet(cut: false)).more, [.allowMode(.acceptEdits)])

        XCTAssertEqual(request(answers: [.allow, .deny], suggestions: [project, session]).choices(on: .sheet(cut: false)).more, [],
                       "no rule when the Mac takes no Always")
        XCTAssertEqual(request().choices(on: .card(whole: true)).more, [])
    }

    func testFaceIDKeepsTheSameSlotsWithNoRuleOrModeAndNeverAllowsFromARow() {
        let faceID = request(gate: .biometric, risk: .destructive, answers: [.allow, .always, .allowMode, .deny],
                             suggestions: [project, session], modes: [.acceptEdits])
        XCTAssertEqual(faceID.choices(on: .card(whole: true)), RequestChoices(leading: .deny, trailing: .allowFaceID, risky: true))
        XCTAssertEqual(faceID.choices(on: .sheet(cut: false)), RequestChoices(leading: .deny, trailing: .allowFaceID, risky: true))
        XCTAssertEqual(faceID.choices(on: .row), RequestChoices(leading: .deny, trailing: .review, risky: true))
        XCTAssertEqual(faceID.choices(on: .card(whole: false)), RequestChoices(leading: .deny, trailing: .review, risky: true))
        XCTAssertEqual(faceID.choices(on: .sheet(cut: true)), RequestChoices(leading: .deny, trailing: .allowFaceID, trailingEnabled: false, risky: true))
    }

    /// Risky turns Deny into the strong button and Allow red: on every surface, for a destructive request or one behind
    /// Face ID, and never for a routine one.
    func testARiskyRequestIsMarkedOnEverySurface() {
        let destructive = request(gate: .biometric, risk: .destructive)
        let unknownGate = request(gate: AllowGate(rawValue: "retina"))
        let oldMac = request(risk: .destructive)
        for surface in surfaces {
            XCTAssertTrue(destructive.choices(on: surface).risky, "\(surface)")
            XCTAssertTrue(unknownGate.choices(on: surface).risky, "an unknown gate asks for Face ID: \(surface)")
            XCTAssertTrue(oldMac.choices(on: surface).risky, "destructive with no gate: \(surface)")
            XCTAssertFalse(request(suggestions: [project, session]).choices(on: surface).risky, "\(surface)")
            XCTAssertFalse(request(gate: .lockScreen, risk: .low).choices(on: surface).risky, "\(surface)")
        }
        // Only what goes ahead turns red; Review and Keep Planning open or ask, and Deny never goes ahead.
        for ahead in [RequestButton.allow, .allowFaceID, .allowMode(.acceptEdits), .sessionRule(session), .always(project), .approve, .approveAcceptEdits] {
            XCTAssertTrue(ahead.allows, "\(ahead)")
        }
        for back in [RequestButton.deny, .review, .reviewPlan, .keepPlanning] { XCTAssertFalse(back.allows, "\(back)") }
    }

    func testWhatHasntAllShownCanBeDeniedButNotAllowed() {
        let plain = request(suggestions: [project, session])
        XCTAssertEqual(plain.choices(on: .sheet(cut: true)), RequestChoices(leading: .deny, trailing: .allow, trailingEnabled: false))
        XCTAssertTrue(plain.choices(on: .sheet(cut: false)).trailingEnabled)
        XCTAssertEqual(plain.choices(on: .card(whole: false)), RequestChoices(leading: .deny, trailing: .review))
        XCTAssertEqual(request(truncated: true).choices(on: .card(whole: true)), RequestChoices(leading: .deny, trailing: .review))
        XCTAssertEqual(request(truncated: true).choices(on: .row), RequestChoices(leading: .deny, trailing: .review))
        XCTAssertEqual(request(.command(String(repeating: "x", count: 40))).choices(on: .row).trailing, .review)
        for surface in surfaces {
            let choices = plain.choices(on: surface)
            let allowsHere = choices.trailing != .review && choices.trailingEnabled
            XCTAssertEqual(allowsHere, [.row, .card(whole: true), .sheet(cut: false)].contains(surface), "\(surface)")
        }
    }

    func testAPlanIsApprovedInTheSheetAndReviewedEverywhereElse() {
        let plan = request(.plan("# Plan"), answers: [.approvePlan, .deny])
        XCTAssertEqual(plan.choices(on: .sheet(cut: false)), RequestChoices(leading: .keepPlanning, trailing: .approve, more: [.approveAcceptEdits]))
        // Cut off, or not all on screen yet: Keep Planning still says what should change, but nothing approves it.
        XCTAssertEqual(request(.plan("# Plan"), answers: [.approvePlan, .deny], truncated: true).choices(on: .sheet(cut: true)),
                       RequestChoices(leading: .keepPlanning, trailing: .approve, trailingEnabled: false))
        for surface in [RequestSurface.row, .card(whole: true), .card(whole: false)] {
            XCTAssertEqual(plan.choices(on: surface), RequestChoices(trailing: .reviewPlan), "\(surface)")
        }
    }

    func testDenyShowsOnlyWhereTheMacTakesIt() {
        let allowOnly = request(answers: [.allow])
        for surface in surfaces { XCTAssertNil(allowOnly.choices(on: surface).leading, "\(surface)") }
    }

    func testEachButtonSendsWhatItAlwaysSent() {
        XCTAssertEqual(RequestButton.allow.answer?.answer, .allow(confirmDestructive: false))
        XCTAssertNil(RequestButton.allow.answer?.mode)
        XCTAssertEqual(RequestButton.allowMode(.acceptEdits).answer?.answer, .allow(confirmDestructive: false))
        XCTAssertEqual(RequestButton.allowMode(.acceptEdits).answer?.mode, .acceptEdits)
        XCTAssertEqual(RequestButton.sessionRule(session).answer?.answer, .always(suggestionID: "s"))
        XCTAssertEqual(RequestButton.always(project).answer?.answer, .always(suggestionID: "p"))
        XCTAssertEqual(RequestButton.deny.answer?.answer, .deny(message: nil))
        XCTAssertEqual(RequestButton.approve.answer?.answer, .approvePlan(acceptEdits: false))
        XCTAssertEqual(RequestButton.approveAcceptEdits.answer?.answer, .approvePlan(acceptEdits: true))
        // These open the sheet, ask for Face ID first, or ask what should change: none sends on its own.
        for opener in [RequestButton.allowFaceID, .review, .reviewPlan, .keepPlanning] { XCTAssertNil(opener.answer, "\(opener)") }
    }

    func testRulesReadInPlainWords() {
        XCTAssertEqual(RuleWords(project.title), RuleWords(place: "In This Project", rule: "swift test *"))
        XCTAssertEqual(RuleWords(session.title), RuleWords(place: "For This Session", rule: "swift test *"))
        XCTAssertEqual(RuleWords("Always allow Bash(npm run test:*) in this project, for everyone").place, "For Everyone in This Project")
        XCTAssertEqual(RuleWords("Always allow Bash(git status), WebFetch(domain:example.com) everywhere"),
                       RuleWords(place: "Everywhere", rule: "git status, Fetches from example.com"))
        XCTAssertEqual(RuleWords("Always allow Bash in this project").rule, "Any command")
        XCTAssertEqual(RuleWords("Always allow mcp__github__create_issue for this session").rule, "mcp__github__create_issue")
        XCTAssertEqual(RuleWords("Allow edits to Sync.swift for the rest of the session"),
                       RuleWords(place: "For This Session", rule: "Edits to Sync.swift"))
        // Words it can't read keep the Mac's, as the item's title with nothing under it.
        let odd = RuleWords("Remember this choice")
        XCTAssertEqual(odd, RuleWords(place: nil, rule: "Remember this choice"))
        XCTAssertEqual(odd.title, "Remember this choice")
        XCTAssertNil(odd.subtitle)
        XCTAssertEqual(RuleWords("Remember this choice", session: true).title, "For This Session", "the Mac's scope names the place")
        // Narrowest first in the menu.
        let ranks = ["for this session", "in this project", "in this project, for everyone", "everywhere"]
            .map { RuleWords("Always allow Bash(ls) \($0)").rank }
        XCTAssertEqual(ranks, ranks.sorted())
        XCTAssertEqual(Set(ranks).count, 4)
    }

    /// A plan's `fix/sync-race` doesn't break at its hyphen; code too long for a line still breaks.
    func testShortInlineCodeStaysOnOneLine() {
        let text = NSMutableAttributedString(string: "then push ")
        text.append(NSAttributedString(string: "fix/sync-race", attributes: [.inlineCode: true]))
        text.append(NSAttributedString(string: " and stop"))
        let start = 10
        XCTAssertFalse(InlineCodeBreaks.joins(text, at: start), "before the code is a fine place to break")
        for offset in start + 1..<start + 13 { XCTAssertTrue(InlineCodeBreaks.joins(text, at: offset), "\(offset)") }
        XCTAssertFalse(InlineCodeBreaks.joins(text, at: start + 13), "after it too")
        XCTAssertFalse(InlineCodeBreaks.joins(text, at: 4))

        let long = NSAttributedString(string: String(repeating: "a-", count: 20), attributes: [.inlineCode: true])
        XCTAssertFalse(InlineCodeBreaks.joins(long, at: 10))
    }

    /// A card's command breaks only between its words, as the transcript keeps inline code whole: `--filter` isn't cut
    /// after its dashes. Nothing shows that isn't in the command, and a word too long for a line still breaks.
    func testACardsCommandBreaksOnlyBetweenItsWords() {
        let command = "swift test --filter SyncEngineTests"
        let font = UIFont.monospacedSystemFont(ofSize: 17, weight: .regular)
        let width = ("swift test --fil" as NSString).size(withAttributes: [.font: font]).width + 0.5
        func lines(_ text: String) -> [String] {
            let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            let utf16 = text as NSString
            var lines: [String] = []
            var start = 0
            while start < utf16.length {
                let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
                lines.append(utf16.substring(with: NSRange(location: start, length: count))
                    .replacingOccurrences(of: "\u{2060}", with: "").trimmingCharacters(in: .whitespaces))
                start += count
            }
            return lines
        }
        XCTAssertEqual(lines(command), ["swift test --", "filter", "SyncEngineTests"], "where it broke before")
        let unbroken = RequestPayload.unbroken(command)
        XCTAssertEqual(lines(unbroken), ["swift test", "--filter", "SyncEngineTests"])
        XCTAssertEqual(unbroken.replacingOccurrences(of: "\u{2060}", with: ""), command)
        XCTAssertEqual(RequestPayload.unbroken("rm -rf ./build\nls"), "rm -\u{2060}rf .\u{2060}/\u{2060}build\nls", "a line break stays one")
        // Too long for a line, a word breaks where the line ends, with nothing added that shows.
        let long = String(repeating: "a-", count: 20)
        let broken = RequestPayload.unbroken(long, longest: 32)
        XCTAssertTrue(broken.contains("\u{200B}"))
        XCTAssertEqual(broken.replacingOccurrences(of: "\u{200B}", with: ""), long)
    }
}
