import Foundation
import SideACore

extension AccountStore {
    private struct SteerContext {
        let provider: AgentProvider
        let accounts: [Account]
        let initialCurrent: String?
        let plannable: [String: AccountUsage]
        let now: Double
    }

    /// Moves the Mac's Claude login, and the logins running sessions read, off full accounts.
    /// Codex: the desktop app keeps its own copy of the login, and OpenAI revokes a login
    /// whose refresh token is used twice, so Codex is never switched automatically.
    func steer(now: Double) async {
        let provider = AgentProvider.claude
        let context = SteerContext(provider: provider, accounts: config.accounts.filter { $0.provider == provider },
                                   initialCurrent: activeIDs[provider], plannable: planning(plannable), now: now)
        if claudeLoginUnread {
            // Taken for no login, new commands would be sent to another account.
            autopilotLog.note("unread", "Whose login the Mac's is can't be checked right now; new commands stay on it.")
        } else { autopilotLog.note("unread", nil) }
        // Logins running sessions read, by slot. Unknown (processes can't be listed) means no
        // trades; only new commands move.
        var slots = busyLogins ?? [:]
        var held: [String: HeldMove] = [:]
        defer { if heldMoves != held { heldMoves = held } }
        autopilotLog.note("busy", busyLogins == nil ? "Running sessions couldn't be listed (\(busyProblem ?? "unknown")); only new commands move." : nil)

        for slot in slots.keys.sorted(by: { slots[$0] == context.initialCurrent && slots[$1] != context.initialCurrent }) {
            guard let id = slots[slot] else { continue }
            await steerSlot(slot, context: context, slotUsage: usageForPlanning(slot: slot, account: id, now: now), slots: &slots, held: &held)
        }
        await steerNewCommands(context: context, slots: slots)
        checkStuckAndExhausted(context: context, slots: slots)
    }

    private func accountName(_ id: String) -> String {
        config.accounts.first { $0.id == id }?.name ?? ""
    }

    /// When Autopilot last moved a login or new commands to `account`, from its records, which outlive a restart.
    private func lastMove(to account: Account) -> Double? {
        rotationRecords.records.last { ($0.kind == .moved || $0.kind == .newCommands) && $0.to == account.name }?.at
    }

    private func makeHeldMove(slot: String, from id: String, to best: String, share: Bool, reason: String) -> HeldMove {
        HeldMove(slot: slot, from: id, to: best, share: share, reason: reason,
                 since: heldMoves[slot].flatMap { $0.from == id && $0.to == best ? $0.since : nil } ?? Date())
    }

    private func steerSlot(_ slot: String, context: SteerContext, slotUsage: [String: AccountUsage],
                           slots: inout [String: String], held: inout [String: HeldMove]) async {
        let now = context.now
        // Settings may have changed during the last trade.
        guard config.smartMode, let id = slots[slot], let account = config.accounts.first(where: { $0.id == id }) else { return }
        let key = "slot \(slot)"
        // A failed read is not evidence of a limit; only a signed-out account moves.
        if perAccount[id]?.failing == true, usage[id]?.stale != true {
            autopilotLog.note(key, "\(account.name): its last usage read failed (\(health[id]?.saved ?? "unknown")), so it isn't moved on that reading.")
            return
        }
        if !account.allowAuto || signingIn.contains(id) {
            autopilotLog.note(key, "\(account.name): \(account.allowAuto ? "signing in" : "Autopilot is off for this account"); not moved.")
            return
        }
        guard !Planner.awaitsReading(account, usage: usage[id], health: health[id]) else {
            autopilotLog.note(key, "\(account.name): its usage hasn't been read yet, so it isn't moved.")
            return
        }
        if let projects = keptLogins[slot] {
            noteKept(account, slot: slot, by: projects, usage: slotUsage[id], now: now)
            return
        }
        // Trade only with an account no session is using, so no session lands on the full one.
        let busyIDs = Set(slots.values)
        let free = config.accounts.filter { $0.provider == context.provider && ($0.id == id || (!busyIDs.contains($0.id) && !signingIn.contains($0.id))) }
        var target = Planner.best(free, usage: slotUsage, health: health, active: id, full: config.moveAt, now: now)
        var partner: String?
        if target == nil, let share = Planner.fableShare(for: slot, slots: slots, models: slotModels, accounts: context.accounts, usage: plannable, health: health,
                                                         excluded: Set([context.initialCurrent].compactMap { $0 }).union(signingIn).union(failingIDs).union(keptAccountIDs), full: config.moveAt, now: now) {
            target = share.account; partner = share.slot
        }
        guard let best = target, best != id else {
            let full = usage[id].map { !Planner.hasHeadroom($0, full: config.moveAt, now: now) } ?? false
            if autopilotLog.note(key, full ? "\(account.name) is full and no free account has room." : nil), full, let value = slotUsage[id] {
                recordRotation(RotationRecord(at: now, kind: .stuck, from: account.name, reason: Planner.tightest(value, now: now).map { "\($0.label) \($0.text(at: now))" } ?? ""))
            }
            if full { noteStuck(account, slot: slot, others: context.accounts, now: now) } else { stuckNotified.remove(slot) }
            return
        }
        if let targetAccount = config.accounts.first(where: { $0.id == best }),
           Planner.priorityMoveWaits(from: account, to: targetAccount, usage: slotUsage[id], movedAt: slotMovedAt[slot] ?? lastMove(to: account), full: config.moveAt, now: now) {
            if autopilotLog.note(key, "\(account.name) → \(targetAccount.name): this login moved recently, so a move only for priority waits.") {
                recordRotation(RotationRecord(at: now, kind: .priorityWait, from: account.name, to: targetAccount.name, reason: "Moved recently"))
            }
            return
        }
        if Planner.waitsForPause(slotUsage[id], quiet: slotQuiet[slot], full: config.moveAt, now: now) {
            autopilotLog.note(key, "\(account.name) → \(accountName(best)): waiting for its sessions to pause (quiet \(Int(slotQuiet[slot] ?? 0))s of \(Int(Planner.pause))s).")
            held[slot] = makeHeldMove(slot: slot, from: id, to: best, share: partner != nil, reason: "Waiting for its sessions to pause, so they keep their cache.")
            return
        }
        // A share moves the partner's sessions too; they keep their cache unless they've paused as well.
        if let partner, (slotQuiet[partner] ?? .infinity) < Planner.pause {
            autopilotLog.note(key, "\(account.name) → \(accountName(best)): waiting for \(accountName(best))'s sessions to pause before a Fable share.")
            held[slot] = makeHeldMove(slot: slot, from: id, to: best, share: true, reason: "Waiting for \(accountName(best))'s sessions to pause before a Fable share.")
            return
        }
        let attempt = "\(slot) \(best)"
        // Before the trade: afterwards these sessions read as the new account's, and its numbers are the old login's.
        let moved = rotationSessions(on: id), limited = limitedSessions
        let reason = partner != nil ? "Fable share" : config.accounts.first { $0.id == best }.map { MoveReason.text(from: account, to: $0, usage: slotUsage[id], now: now, full: config.moveAt) } ?? ""
        do {
            try await swap(slot, best, share: partner != nil)
        } catch {
            autopilotLog.note(key, "\(account.name) → \(accountName(best)): move failed: \(error.localizedDescription)")
            if !swapFailures.contains(attempt) {
                swapFailures.insert(attempt)
                notify("Couldn't move off \(account.name)", "\(accountName(best)) has room, but moving \(account.name)'s sessions failed: \(error.localizedDescription) Switch in the menu, or see autopilot.log.")
            }
            return
        }
        swapFailures.remove(attempt)
        stuckNotified.remove(slot)
        slotMovedAt[slot] = now
        autopilotLog.note(key, nil)
        autopilotLog.write("\(account.name) → \(accountName(best)): moved\(partner.map { " (Fable share with \(accountName($0)))" } ?? "").")
        recordRotation(RotationRecord(at: now, kind: .moved, from: account.name, to: accountName(best), reason: reason, sessions: moved), limited: limited)
        pushMoved(to: accountName(best), reason: reason)
        slots[slot] = best; if best == context.initialCurrent { await activate(best) }
        if let partner {
            slotMovedAt[partner] = now
            stuckNotified.remove(partner)
            slots[partner] = id
            notify("Fable continues on \(accountName(best))", "\(accountName(id)) spent its Fable share. Its Fable sessions continue as \(accountName(best)), and \(accountName(best))'s other sessions continue as \(accountName(id)).")
            island.show(.track, "Fable continues on \(accountName(best))", "\(accountName(best))'s other sessions now run on \(accountName(id)), which still has room.")
        } else {
            notify("Now playing: \(accountName(best))", "\(accountName(id)) is near its limit. Its running sessions continue as \(accountName(best)) within a minute, nothing to restart.")
            island.show(.track, "Now playing: \(accountName(best))", "\(accountName(id)) is near its limit; its sessions continue as \(accountName(best)).")
        }
    }

    private func steerNewCommands(context: SteerContext, slots: [String: String]) async {
        if config.smartMode, shellSwitching, let current = activeIDs[context.provider], !signingIn.contains(current),
           let from = config.accounts.first(where: { $0.id == current }), from.allowAuto,
           !(perAccount[current]?.failing == true && usage[current]?.stale != true),
           !Planner.awaitsReading(from, usage: usage[current], health: health[current]),
           let best = Planner.newCommands(from: current, among: config.accounts.filter { $0.provider == context.provider && ($0.id == current || !signingIn.contains($0.id)) },
                                          usage: context.plannable, health: health, busy: Set(slots.values), kept: keptAccountIDs, full: config.moveAt, now: context.now),
           let to = config.accounts.first(where: { $0.id == best }),
           !Planner.priorityMoveWaits(from: from, to: to, usage: context.plannable[current], movedAt: commandsMovedAt ?? lastMove(to: from), full: config.moveAt, now: context.now) {
            let reason = MoveReason.text(from: from, to: to, usage: context.plannable[current], now: context.now, full: config.moveAt)
            await activate(best)
            autopilotLog.write("New commands: \(accountName(current)) → \(accountName(best))\(activeIDs[context.provider] == best ? "" : " failed\(error.map { ": \($0)" } ?? "")").")
            if activeIDs[context.provider] == best {
                recordRotation(RotationRecord(at: context.now, kind: .newCommands, from: accountName(current), to: accountName(best), reason: reason))
                pushMoved(to: accountName(best), reason: reason)
                notify("Now playing: \(accountName(best))", "\(accountName(current)) is near its limit. New claude commands use \(accountName(best)).")
                island.show(.track, "Now playing: \(accountName(best))", "New claude commands use \(accountName(best)).")
            }
        }
        if config.smartMode, activeIDs[context.provider] == nil, !claudeLoginUnread, shellSwitching,
           let best = Planner.best(context.accounts, usage: context.plannable, health: health, active: nil, full: config.moveAt, now: context.now) {
            await activate(best)
        }
    }

    private func checkStuckAndExhausted(context: SteerContext, slots: [String: String]) {
        if let current = activeIDs[context.provider], !slots.values.contains(current),
           let account = context.accounts.first(where: { $0.id == current }), account.allowAuto {
            let full = usage[current].map { !Planner.hasHeadroom($0, full: config.moveAt, now: context.now) } ?? false
            if full, (Planner.best(context.accounts, usage: context.plannable, health: health, active: current, full: config.moveAt, now: context.now) ?? current) == current {
                noteStuck(account, slot: "new commands", others: context.accounts, now: context.now)
            } else { stuckNotified.remove("new commands") }
        }
        if let next = Planner.nextAvailable(context.accounts, usage: context.plannable, full: config.moveAt, now: context.now),
           Planner.best(context.accounts, usage: context.plannable, health: health, active: activeIDs[context.provider], full: config.moveAt, now: context.now) == nil {
            if !exhaustedNotified {
                exhaustedNotified = true
                pushAllOut(fable: fableMode, back: next.0.name, at: next.1)
                notify(fableMode ? "Fable is used up" : "All tracks played",
                       fableMode ? "Every account has spent its Fable share. Switch to another model, or wait until \(UsageBar.format(next.1))."
                                 : "\(next.0.name) is back \(UsageBar.format(next.1)).")
                island.show(.limit, fableMode ? "Fable is used up" : "All tracks played",
                            fableMode ? "Every account has spent its Fable share until \(UsageBar.format(next.1))." : "\(next.0.name) is back \(UsageBar.format(next.1)).")
            }
        } else { exhaustedNotified = false }
    }

    func noteStuck(_ account: Account, slot: String, others: [Account], now: Double) {
        guard stuckNotified.insert(slot).inserted else { return }
        let signedOut = Planner.signedOut(others, except: account.id, health: health)
        let inUse = others.first { other in
            other.id != account.id && other.ready && other.allowAuto && health[other.id]?.takesWork != false && (busyLogins ?? [:]).values.contains(other.id)
                && plannable[other.id].map { Planner.hasHeadroom($0, full: config.moveAt, now: now) } == true
        }
        var fixes: [String] = []
        if !signedOut.isEmpty { fixes.append("sign in to \(signedOut.map(\.name).joined(separator: ", "))") }
        if let inUse, config.pool != true { fixes.append("turn on Pool mode so these sessions can share \(inUse.name) next time") }
        let reset = usage[account.id].flatMap { value in [value.fiveHour, value.weekly].compactMap { $0 }.filter { $0.percent >= config.moveAt }.compactMap(\.resetsAt).max() }
        let wait = reset.map { "\(account.name) is back \(UsageBar.format($0))." } ?? ""
        pushStuck(account, reset: reset)
        let advice = fixes.isEmpty ? "" : " To keep going, " + fixes.joined(separator: ", or ") + "."
        let body = (wait + advice).trimmingCharacters(in: .whitespaces)
        guard let free = signedOut.first else { notify("\(account.name) is full, with no account free", body); return }
        guard signInAsked.insert(free.id).inserted else { return }
        notify("\(account.name) is full; \(free.name) needs a sign-in", body, signIn: free.id)
    }
}
