import Foundation
import SideACore

extension HostedSessions {
    enum AccountPromptLook: Equatable, Sendable {
        case none(ready: Bool)
        case answered
        case left
    }

    struct AccountPromptOptions: Equatable, Sendable {
        /// Stays false unless a person asked: Esc on the login picker would cancel a sign-in they started.
        var picker = false
        /// Allows "Copy to your current account and continue" without an email when Side A itself swapped the login.
        var allowUnnamed = false
        /// Answers Claude's usage-limit menu with "Stop and wait" (never usage credits) once the account has room again.
        var stopLimit = false
        /// Auto-resumes the session after answering the dialog or when a refused message sits back in the composer.
        var resume: String?
    }

    /// `picker` stays false unless a person asked: Esc on the login picker would cancel a sign-in they started.
    @discardableResult
    func continueOnThisLogin(_ name: String, picker: Bool = false, options: AccountPromptOptions = .init(),
                             known: @escaping (String) -> Bool) async -> AccountPromptLook {
        guard sessions.first(where: { $0.name == name })?.agent == .claude, let pane = target(name) else { return .left }
        var effective = options
        if picker { effective.picker = true }
        let shown = await capture(pane)
        guard needsAttention(shown, options: effective) else { return .none(ready: Hosting.ready(.claude, screen: shown)) }
        await lock(Self.composer(name))
        defer { unlock(Self.composer(name)) }
        return await continueOnThisLogin(pane, options: effective, known: known)
    }

    @discardableResult
    func continueOnThisLogin(own: TerminalFocus.TmuxPane, picker: Bool = false, options: AccountPromptOptions = .init(),
                             known: @escaping (String) -> Bool) async -> AccountPromptLook {
        let pane = Pane(tmux: own.tmux, server: ["-u", "-S", own.socket], id: own.pane)
        var effective = options
        if picker { effective.picker = true }
        let shown = await capture(pane)
        guard needsAttention(shown, options: effective) else { return .none(ready: Hosting.ready(.claude, screen: shown)) }
        await TerminalTyping.lock(own)
        defer { TerminalTyping.unlock(own) }
        return await continueOnThisLogin(pane, options: effective, known: known)
    }

    private func needsAttention(_ screen: String, options: AccountPromptOptions) -> Bool {
        if Hosting.accountPrompt(screen: screen) != nil { return true }
        if options.stopLimit, Hosting.limitPrompt(screen: screen) != nil { return true }
        if options.resume != nil, Hosting.refusedAccountNotice(screen: screen) || Hosting.ready(.claude, screen: screen) { return true }
        return false
    }

    private func continueOnThisLogin(_ pane: Pane, options: AccountPromptOptions, known: (String) -> Bool) async -> AccountPromptLook {
        var answered = false
        var resumed = false
        for _ in 0..<4 {
            let screen = await capture(pane)
            if options.stopLimit, Hosting.limitPrompt(screen: screen) != nil {
                guard await answerLimitPrompt(pane) else { return answered ? .answered : .left }
                answered = true
                continue
            }
            if Hosting.accountPrompt(screen: screen) != nil {
                guard await answerAccountPrompt(pane, options: options, known: known) else { return answered ? .answered : .left }
                answered = true
                let settled = await settleAfterCopy(pane, expectsResume: options.resume != nil)
                if Hosting.accountPrompt(screen: settled) != nil { continue }
                if options.resume == nil || Hosting.claudeWorking(screen: settled) { return .answered }
                continue
            }
            guard let resume = options.resume, !resumed else {
                return answered || resumed ? .answered : .none(ready: Hosting.ready(.claude, screen: screen))
            }
            switch await submitResume(pane, text: resume, screen: screen) {
            case .openedPrompt: continue
            case .sent:
                resumed = true
                return .answered
            case .working: return answered ? .answered : .none(ready: true)
            case .notReady: return answered ? .answered : .none(ready: false)
            case .left: return answered ? .answered : .left
            }
        }
        return answered || resumed ? .answered : .left
    }

    private func answerLimitPrompt(_ pane: Pane) async -> Bool {
        for _ in 0..<8 {
            guard let prompt = Hosting.limitPrompt(screen: await capture(pane)) else { return true }
            guard case .press(let key) = Hosting.limitPromptStep(prompt) else { return false }
            guard await run(pane, ["send-keys", "-t", pane.id, key]).status == 0 else { return false }
            let changed = await waitFor(pane, seconds: 5) { Hosting.limitPrompt(screen: $0) == prompt ? nil : true }
            guard changed != nil else { return false }
            if key == "Enter" {
                return await waitFor(pane, seconds: 8) { Hosting.limitPrompt(screen: $0) == nil ? true : nil } != nil
            }
        }
        return false
    }

    private func answerAccountPrompt(_ pane: Pane, options: AccountPromptOptions, known: (String) -> Bool) async -> Bool {
        var confirmed = false
        for _ in 0..<10 {
            guard let prompt = Hosting.accountPrompt(screen: await capture(pane)) else { return confirmed }
            let key: String
            switch Hosting.accountPromptStep(prompt, known: known, allowUnnamed: options.allowUnnamed) {
            case .press(let pressed): key = pressed
            case .leave:
                guard options.picker, prompt == .loginPicker else { return false }
                key = "Escape"
            }
            guard await run(pane, ["send-keys", "-t", pane.id, key]).status == 0 else { return false }
            if case .copyConfirm(_, let selected, let target) = prompt, selected == target { confirmed = true }
            _ = await waitFor(pane, seconds: 5) { Hosting.accountPrompt(screen: $0) == prompt ? nil : true }
        }
        return false
    }

    private func settleAfterCopy(_ pane: Pane, expectsResume: Bool) async -> String {
        guard expectsResume else { return await capture(pane) }
        if let settled = await waitFor(pane, seconds: 8, { screen in
            if Hosting.accountPrompt(screen: screen) != nil { return screen }
            if Hosting.claudeWorking(screen: screen) { return screen }
            if Hosting.ready(.claude, screen: screen) { return screen }
            return nil
        }) { return settled }
        return await capture(pane)
    }

    private enum ResumeOutcome { case openedPrompt, sent, working, notReady, left }

    private func submitResume(_ pane: Pane, text: String, screen: String) async -> ResumeOutcome {
        if Hosting.dialog(.claude, screen: screen) { return .left }
        if Hosting.claudeWorking(screen: screen) { return .working }
        switch Hosting.composer(.claude, screen: screen) {
        case .none:
            return .notReady
        case .text(let draft):
            // Only submit text Claude itself put back after a refusal, or a leftover of Side A's own resume text.
            guard Hosting.refusedAccountNotice(screen: screen) || Hosting.owned(sent: text, agent: .claude, screen: screen) != nil else {
                return .left
            }
            guard await run(pane, ["send-keys", "-t", pane.id, "Enter"]).status == 0 else { return .left }
            let next: String
            if let found = await waitFor(pane, seconds: 8, { shown in
                if Hosting.accountPrompt(screen: shown) != nil { return shown }
                if Hosting.claudeWorking(screen: shown) { return shown }
                if Hosting.composer(.claude, screen: shown) != .text(draft) { return shown }
                return nil
            }) { next = found } else { next = await capture(pane) }
            return Hosting.accountPrompt(screen: next) != nil ? .openedPrompt : .sent
        case .empty:
            guard Hosting.ready(.claude, screen: screen) else { return .notReady }
            let clean = Hosting.clean(text)
            guard !clean.isEmpty, await pasteInto(pane, text: clean) else { return .left }
            guard await ComposerWay.owned(clean, agent: .claude, pasted: true, screen: { await self.capture(pane) }) != nil else {
                return .left
            }
            guard await run(pane, ["send-keys", "-t", pane.id, "Enter"]).status == 0 else { return .left }
            let next: String
            if let found = await waitFor(pane, seconds: 8, { shown in
                if Hosting.accountPrompt(screen: shown) != nil { return shown }
                if Hosting.claudeWorking(screen: shown) { return shown }
                if Hosting.composer(.claude, screen: shown) == .empty { return shown }
                return nil
            }) { next = found } else { next = await capture(pane) }
            return Hosting.accountPrompt(screen: next) != nil ? .openedPrompt : .sent
        }
    }

    private func pasteInto(_ pane: Pane, text: String) async -> Bool {
        let buffer = "sidea-resume-\(getpid())-\(UUID().uuidString.prefix(8))"
        let args = pane.server + Self.paste(buffer: buffer, into: pane.id)
        let pasted = await Self.process(pane.tmux, args, input: Data(text.utf8), environment: pane.environment, timeout: 10)
        if pasted.status != 0 {
            _ = await run(pane, ["delete-buffer", "-b", buffer])
            return false
        }
        return true
    }
}
