import Foundation
import SideAProtocol

extension SyncEngine {
    /// A frame that doesn't decode still took its place in the sequence: without its seq the next frame reads as a gap,
    /// and the Mac replays this one again. Its change is lost, so the state is read afresh over REST.
    /// Returns what to do when the socket must be dropped: a welcome or snapshot has no `seq` to place it by, and without
    /// it the connection never goes live, or every later event waits for a snapshot that has been and gone.
    func skipped(_ data: Data) async -> Next? {
        struct Frame: Decodable { var type: String?; var seq: Int? }
        let frame = try? JSONDecoder().decode(Frame.self, from: data)
        if let type = frame?.type, ["welcome", "snapshot"].contains(type) {
            KitLog.log(.sync, "\(type) did not decode; connecting again")
            return .backoff("Couldn't read the state from \(endpoint.name)")
        }
        guard let seq = frame?.seq, recon.undecodable(seq: seq) else { return nil }
        KitLog.log(.sync, "event \(seq) did not decode; refreshing state")
        do { try await refresh() } catch {
            // Counted as had, the next hello's `lastSeq` would skip it for good: a lost `request.add` would never show.
            KitLog.log(.sync, "refresh after event \(seq) failed: \(error); asking for it again")
            recon.unskip(seq)
            return .now
        }
        return nil
    }

    func keepalive(_ socket: any SocketConnection, _ generation: Int) async {
        var sincePresence = 0.0
        // A stuck Mac opens too, from what it last saved, and says so only when asked.
        if stored.macCan(.ping) { await pingMac() }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(timing.ping))
            guard !Task.isCancelled else { return }
            guard await Self.ping(socket, within: timing.pongWithin) else { return lost(socket, generation) }
            proven(socket: generation)
            sincePresence += timing.ping
            if sincePresence >= timing.presence {
                sincePresence = 0
                await sendPresence()
                // The socket's pongs come from the Mac's server, which runs on while the main thread is stuck.
                if stored.macCan(.ping) { await pingMac() }
            }
            // Beside the heartbeat, not in it: a slow answer mustn't hold up noticing a dead socket.
            if foreground { Task { await self.keepWarm() } }
        }
    }

    /// A connection nobody uses is dropped at both ends, and a tap after a while of reading would wait for a new one's
    /// handshake. While the app is in front one is kept, by a request that goes with the heartbeat when it is needed.
    private func keepWarm() async {
        guard var request = try? await client.request("GET", stored.macCan(.ping) ? "/v1/ping" : "/v1/hello") else { return }
        request.timeoutInterval = timing.pingWithin
        await client.transport.keepWarm(request, for: timing.ping)
    }

    func proven(socket generation: Int? = nil) {
        guard generation == nil || generation == socketGeneration else { return }
        heardAt = now()
        stored.heardAt = heardAt
        heard += 1
    }

    static func ping(_ socket: any SocketConnection, within seconds: Double) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            group.addTask {
                do { try await socket.sendPing(); return true } catch { return false }
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// iOS can kill a suspended app's socket without a close, so a socket that looks live has to prove it.
    /// Keeps `.live` while verifying so healthy foreground resumes don't trigger false disconnect/reconnect effects.
    func checkSocket(away: Double) {
        guard let socket else { return }
        let generation = socketGeneration
        let silence = now() - heardAt
        if silence >= timing.macForgets { return lost(socket, generation) }
        let unproven = silence > timing.provenFor
        let deadline = unproven || away >= timing.longAway ? timing.resumePong : timing.foregroundPong
        let before = heard
        probe?.cancel()
        probe = Task {
            let alive = await withTaskGroup(of: Bool?.self) { group in
                group.addTask { await Self.ping(socket, within: deadline) }
                group.addTask {
                    await self.silentWhileMacAnswers(since: before, generation) ? false : nil
                }
                for await outcome in group {
                    if let outcome {
                        group.cancelAll()
                        return outcome
                    }
                }
                return false
            }
            guard !Task.isCancelled, generation == socketGeneration else { return }
            guard alive || heard > before else { return lost(socket, generation) }
            proven(socket: generation)
            await sendPresence()
            Task { await self.drain() }
        }
    }

    func silentWhileMacAnswers(since before: Int, _ generation: Int) async -> Bool {
        let start = now()
        do { try await Task.sleep(for: .seconds(timing.silentCheck)) } catch { return false }
        guard !Task.isCancelled, heard == before, generation == socketGeneration, await hostAnswers() else { return false }
        let left = timing.silentFor - (now() - start)
        if left > 0 {
            do { try await Task.sleep(for: .seconds(left)) } catch { return false }
        }
        return !Task.isCancelled && heard == before && generation == socketGeneration
    }

    /// A Mac with `ping` answers it off its main thread: a stall there, not a dead socket, is why the socket went quiet.
    func hostAnswers() async -> Bool {
        if stored.macCan(.ping) { return await pingMac().map { $0.stall == nil } ?? false }
        guard var request = try? await client.request("GET", "/v1/hello") else { return false }
        request.timeoutInterval = 3
        return (try? await client.send(request)) != nil
    }

    /// No pong: a half-open socket never ends by itself, so it's closed here and the loop connects again.
    func lost(_ socket: any SocketConnection, _ generation: Int) {
        guard generation == socketGeneration else { return }
        set(cause == .unknown ? .connecting : .offline(retryAt: now(), reason: "No answer from the Mac", cause: cause))
        socket.close(code: 4008, reason: "no pong")
    }

    /// A hello that failed for want of an answer. A Mac with `ping` answers `busy` when it's stuck, so for one a timeout
    /// says it's stuck only when ping says so. For one without, a request taken but never answered says Side A is stuck
    /// until a hello is answered, or fails another way.
    func unanswered(_ error: Error) async -> Next {
        let urlError = error as? URLError
        if stored.macCan(.ping) {
            if urlError?.code == .timedOut {
                let ping = await pingMac()
                // Clear a prior `.notResponding` only once the Mac answers cleanly; never infer one from silence.
                if ping != nil, stored.stall == nil, cause == .notResponding { cause = .unknown }
            } else if stored.stall == nil, cause == .notResponding {
                cause = .unknown
            }
            return .nextAddress(error.localizedDescription)
        }
        if urlError?.isUnanswered == true {
            cause = .notResponding
        } else if cause == .notResponding {
            cause = .unknown
        }
        return .nextAddress(error.localizedDescription)
    }
}
