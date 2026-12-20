import Foundation
@testable import SideA
import Testing

private let fakeClaude = #"""
#!/usr/bin/env python3
import os, re, signal, sys, time, tty
out = sys.argv[1]
open(out + ".pid", "w").write(str(os.getpid()))
open(out + ".args", "w").write(repr(sys.argv[1:]))
open(out + ".pin", "w").write(os.environ.get("SIDE_A_PIN", ""))
if "stubborn" in sys.argv:
    signal.signal(signal.SIGHUP, signal.SIG_IGN); signal.signal(signal.SIGTERM, signal.SIG_IGN)
tty.setraw(0)
echoed, buffer, shown, ignore_enter = [], "", None, True
MODELS = [("Default (recommended)", ["low", "medium", "high", "xhigh", "max"]), ("Opus 5.5", ["low", "medium", "high", "xhigh", "max"]),
          ("Sonnet 5.5", ["low", "medium", "high", "max"]), ("Haiku 5.5", []), ("Opus 5", ["low", "medium", "high", "max"])]
MODES = ["⏸ manual mode on", "⏵⏵ accept edits on", "⏸ plan mode on", "⏵⏵ auto mode on"]
model, effort, mode, screen, selected, pending = 1, "medium", 3, None, 1, "medium"
trusting, stash = False, None
if "untrusted" in sys.argv or "elsewhere" in sys.argv: screen = "trust"
def note(line):
    with open(out, "a") as f: f.write(line + "\n")
def draw():
    w = lambda s: os.write(1, (re.sub(r"\x1b\[[0-9;]*m", "", s) if "plain" in sys.argv else s).encode())
    w("\x1b[2J\x1b[H\x1b[?2004h")
    for line in echoed[-5:]:
        w("❯ " + line + "\r\n")
    if screen == "trust":
        w(" Accessing workspace:\r\n " + ("/somewhere/else" if "elsewhere" in sys.argv else os.getcwd()) + "\r\n")
        w(" Quick safety check: Is this a project you created or one you trust?\r\n")
        w(("   No, exit\r\n ❯ Yes, I trust this folder" if trusting else " ❯ No, exit\r\n   Yes, I trust this folder") + "\r\n")
        w(" Enter to confirm · Esc to cancel")
        return
    if screen == "picker":
        w("   Select model\r\n")
        for i, (name, _) in enumerate(MODELS):
            w(("   ❯ " if i == selected else "     ") + "%d.  %-22s Fast for tests\r\n" % (i + 1, name + (" ✔" if i == model else "")))
        levels = MODELS[selected][1]
        w(("   ● %s effort ←/→ to adjust\r\n" % pending.capitalize()) if levels else "   Effort not supported\r\n")
        w("   Enter to set as default · s to use this session only · Esc to cancel")
        return
    if screen == "slider":
        levels = MODELS[model][1]
        cols = {"low": 0, "medium": 8, "high": 19, "xhigh": 28, "max": 39}
        w("   Effort\r\n" + " " * 29 + "─" * (cols[pending] + len(pending) // 2) + "▲" + "─" * 10 + "\r\n")
        w(" " * 29 + "low     medium     high     xhigh      max\r\n")
        w("   ←/→ to adjust · Enter to confirm · s for this session only · Esc to cancel")
        return
    if screen and screen.startswith("confirm"):
        target = screen.split(":", 1)[1]
        w("   Switch model?\r\n   " + ("A PreModelSwitch hook asked you to confirm" if "hooked" in sys.argv else "Your next response will be slower") + "\r\n")
        w("   ❯ 1. Yes, switch to " + target + "\r\n     2. No, go back")
        return
    if buffer.startswith("/") and " " not in buffer:
        w("  ❯ " + buffer + "      Run " + buffer[1:] + "\r\n")
    if stash: w(" " * 12 + "\x1b[38;5;246m◐ medium · /effort · draft stashed\x1b[0m   \r\n")
    w("─" * 40 + "\r\n")
    w("❯\u00a0" + (shown or buffer) if (shown or buffer) else ("❯\u00a0Try \"refactor <filepath>\"" if "plain" in sys.argv else "❯\u00a0\x1b[2mTry \"refactor <filepath>\"\x1b[0m"))
    w("\r\n" + "─" * 40 + "\r\n  \x1b[2m" + MODES[mode] + ("" if mode == 0 else " (shift+tab to cycle)") + "\x1b[0m")
def apply_model():
    global model, effort, screen
    model, effort, screen = selected, pending if MODELS[selected][1] else None, None
    note("MODEL %s %s" % (MODELS[model][0], effort)); echoed.append("⎿ Set model to %s for this session only" % MODELS[model][0])
def key(name):
    global screen, selected, pending, effort, mode, trusting
    if screen == "trust":
        if name in ("Up", "Down"): trusting = not trusting
        elif name == "Enter" and trusting: note("TRUSTED"); screen = None
        elif name in ("Enter", "Escape"): note("TRUST " + name); sys.exit(0)
    elif screen == "picker":
        levels = MODELS[selected][1]
        if name in ("Up", "Down"):
            selected = (selected + (1 if name == "Down" else -1)) % len(MODELS)
            levels = MODELS[selected][1]
            if levels and pending not in levels: pending = "high"
        elif name in ("Left", "Right") and levels:
            pending = levels[max(0, min(len(levels) - 1, levels.index(pending) + (1 if name == "Right" else -1)))]
        elif name == "s":
            if any(not line.startswith("⎿") for line in echoed) and selected != model: screen = "confirm:" + MODELS[selected][0]
            else: apply_model()
        elif name == "Enter": note("DEFAULT"); screen = None
        elif name == "Escape": screen = None; echoed.append("⎿ Cancelled")
    elif screen == "slider":
        levels = MODELS[model][1]
        if name in ("Left", "Right"):
            pending = levels[max(0, min(len(levels) - 1, levels.index(pending) + (1 if name == "Right" else -1)))]
        elif name == "s":
            effort, screen = pending, None
            note("EFFORT " + effort); echoed.append("⎿ Set effort level to %s (this session only): ok" % effort)
        elif name == "Enter": note("DEFAULT"); screen = None
        elif name == "Escape": screen = None; echoed.append("⎿ Cancelled")
    elif screen and screen.startswith("confirm"):
        if name == "Enter": apply_model()
        elif name == "Escape": screen = "picker"
    elif name == "BTab":
        mode = (mode + 1) % len(MODES); note("MODE " + MODES[mode])
    elif name == "Escape": note("ESC")
draw()
data = b""
while True:
    try: chunk = os.read(0, 65536)
    except OSError: chunk = b""
    # The terminal goes when the pane's shell exits; a stubborn agent carries on regardless.
    if not chunk: time.sleep(60) if "stubborn" in sys.argv else sys.exit(1)
    data += chunk
    while data:
        if data.startswith(b"\x1b[200~"):
            end = data.find(b"\x1b[201~")
            if end < 0: break
            text = data[6:end].decode().replace("\r", "\n")
            buffer += text
            if "\n" in text or len(text) > 200: shown = "[Pasted text #1 +%d lines]" % (text.count("\n") + 1)
            data = data[end + 6:]
        elif data[:3] in (b"\x1b[Z", b"\x1b[A", b"\x1b[B", b"\x1b[C", b"\x1b[D", b"\x1bOA", b"\x1bOB", b"\x1bOC", b"\x1bOD"):
            key({"Z": "BTab", "A": "Up", "B": "Down", "C": "Right", "D": "Left"}[chr(data[2])]); data = data[3:]
        elif screen and data[:1] in (b"\r", b"s", b"\x1b"):
            key({b"\r": "Enter", b"s": "s", b"\x1b": "Escape"}[data[:1]]); data = data[1:]
        elif screen:
            data = data[1:]
        elif data[:1] == b"\r":
            data = data[1:]
            if buffer in ("/model", "/effort"):
                screen, buffer = ("picker" if buffer == "/model" else "slider"), ""
                selected, pending = model, effort or "medium"
                continue
            if ignore_enter or buffer.startswith("STICKY"): ignore_enter = False; continue
            if buffer == "/exit": sys.exit(0)
            with open(out, "a") as f: f.write(repr(buffer) + "\n")
            echoed.append(buffer.split("\n")[0]); buffer, shown = "", None
            if stash: (buffer, shown), stash = stash, None
        elif data[:1] == b"\x13":
            data = data[1:]
            if "nostash" in sys.argv: pass
            elif buffer: stash, buffer, shown = (buffer, shown), "", None
            elif stash: (buffer, shown), stash = stash, None
        elif data[:1] == b"\x15":
            data = data[1:]; buffer, shown = "", None
        elif data[:1] == b"\x1b":
            data = data[1:]
            key("Escape")
        else:
            buffer += data[:1].decode(errors="replace"); data = data[1:]
    draw()
"""#

struct HostedFixture {
    let base: URL
    let root: URL
    let tmux: String
    let socket: String

    init() throws {
        base = URL(fileURLWithPath: "/tmp").appendingPathComponent("sa-\(UUID().uuidString.prefix(8))")
        root = base.appendingPathComponent("Side A")
        let project = base.appendingPathComponent("app")
        let submitted = base.appendingPathComponent("submitted")
        socket = base.appendingPathComponent("s").path
        let home = base.appendingPathComponent("home"), bin = base.appendingPathComponent("bin")
        for folder in [root.appendingPathComponent("runtime"), project, home, bin] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let fake = bin.appendingPathComponent("claude")
        try fakeClaude.replacingOccurrences(of: "sys.argv[1]", with: "'\(submitted.path)'").write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try "export PATH=\(bin.path):$PATH\n".write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? ""
    }

    var environment: [String: String] { ["SIDE_A_TMUX_SOCKET": socket, "HOME": base.appendingPathComponent("home").path] }

    func bridge(_ args: [String]) async throws -> Data {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("bridge/sidea_bridge.py").path
        let result = await HostedSessions.process("/usr/bin/python3", [script, "--root", root.path] + args, environment: environment, timeout: 30)
        return Data(result.output.utf8)
    }

    /// Synchronous teardown for the manual harness's signal callback.
    func stop() {
        if !tmux.isEmpty {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tmux)
            process.arguments = ["-S", socket, "kill-server"]
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                Issue.record(error)
            }
        }
        if FileManager.default.fileExists(atPath: base.path) {
            do { try FileManager.default.removeItem(at: base) } catch { Issue.record(error) }
        }
    }
}
