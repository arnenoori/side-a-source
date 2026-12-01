import Foundation

/// Launch flags for looking at the orb. Only a debug build reads them.
enum CallOrbDebug {
    /// `--orb-canvas`: the canvas drawing, never the shader: the fallback, and the two side by side.
    static let canvas: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--orb-canvas")
        #else
        false
        #endif
    }()

    #if DEBUG
    /// `--orb-cycle`: every orb goes through each mood in turn, three and a half seconds each and reconnecting seven, as
    /// its pulse is slow, with a voice like speech while you or the voice talk, whatever its call is doing.
    static let cycling = ProcessInfo.processInfo.arguments.contains("--orb-cycle")
    /// `--orb-stats`: how long each frame takes, on the CPU and the GPU, to the log every two seconds.
    static let stats = ProcessInfo.processInfo.arguments.contains("--orb-stats")

    static let moods: [(look: CallOrbLook, you: Bool, voice: Bool)] = [
        (CallOrbLook(.connecting), false, false), (CallOrbLook(.listening), false, false), (CallOrbLook(.hearing), true, false),
        (CallOrbLook(.thinking), false, false), (CallOrbLook(.speaking), false, true), (CallOrbLook(.needsYou), false, false),
        (CallOrbLook(.listening, muted: true), false, false), (CallOrbLook(.reconnecting), false, false), (CallOrbLook(.ended), false, false),
    ]
    static let stays = moods.map { $0.look.form.flicker > 0 ? 7.0 : 3.5 }

    static func cycle(at date: Date) -> CallOrbFrame? {
        guard cycling else { return nil }
        let clock = date.timeIntervalSinceReferenceDate
        var into = clock.truncatingRemainder(dividingBy: stays.reduce(0, +))
        var index = 0
        while index < stays.count - 1, into >= stays[index] {
            into -= stays[index]
            index += 1
        }
        let now = moods[index], before = moods[(index + moods.count - 1) % moods.count]
        let linear = min(1, into / CallOrbMorph.length)
        let form = before.look.form.mixed(with: now.look.form, by: linear * linear * (3 - 2 * linear))
        // Syllables about five a second, some louder than others, and a breath every couple of seconds.
        let syllables = max(0, sin(clock * 2 * .pi * 4.6)) * (0.55 + 0.45 * sin(clock * 1.7))
        let speech = (clock.truncatingRemainder(dividingBy: 2.4) < 2 ? 1 : 0.05) * (0.15 + 0.75 * syllables)
        return CallOrbFrame(form: form, you: now.you ? speech : 0, voice: now.voice ? speech : 0, time: clock.truncatingRemainder(dividingBy: 3600))
    }
    #endif
}
