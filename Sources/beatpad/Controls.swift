import Foundation
import Darwin

// MARK: - Keyboard controls while playing

enum ControlKey: Equatable { case stronger, weaker, later, earlier, mute, kickOnly, help, quit }

struct ControlSettings: Equatable {
    static let levelStep = 0.05, offsetStepMs = 10.0
    var level: Double, offsetMs: Double, kickOnly: Bool
    var muted = false
    init(level: Double, offsetMs: Double, kickOnly: Bool) {
        self.level = level; self.offsetMs = offsetMs; self.kickOnly = kickOnly
    }
    mutating func apply(_ key: ControlKey) {
        switch key {
        // Round to whole percent so repeated steps don't accumulate floating-point error.
        case .stronger: level = min(1, ((level + Self.levelStep) * 100).rounded() / 100)
        case .weaker: level = max(0, ((level - Self.levelStep) * 100).rounded() / 100)
        case .later: offsetMs += Self.offsetStepMs
        case .earlier: offsetMs -= Self.offsetStepMs
        case .mute: muted.toggle()
        case .kickOnly: kickOnly.toggle()
        case .help, .quit: break
        }
    }
    /// Flags that reproduce these settings on the next run.
    var flags: String {
        String(format: "--level %g --offset-ms %g", level, offsetMs) + (kickOnly ? " --kick-only" : "")
    }
    var summary: [String] {
        [muted ? "muted" : String(format: "strength %.0f%%", level * 100), String(format: "offset %+.0f ms", offsetMs)]
            + (kickOnly ? ["kicks only"] : [])
    }
}

/// Decodes one read() worth of terminal input; unknown keys and escape sequences are ignored.
func controlKeys(_ bytes: [UInt8]) -> [ControlKey] {
    var keys: [ControlKey] = [], i = 0
    while i < bytes.count {
        if bytes[i] == 0x1B {
            guard i + 2 < bytes.count, bytes[i + 1] == UInt8(ascii: "[") || bytes[i + 1] == UInt8(ascii: "O") else { i += 1; continue }
            // Skip parameters, so a modified arrow such as ESC [ 1 ; 2 A is one sequence.
            var end = i + 2
            while end < bytes.count && !(0x40...0x7E).contains(bytes[end]) { end += 1 }
            if end == i + 2 {
                switch bytes[end] {
                case UInt8(ascii: "A"): keys.append(.stronger)
                case UInt8(ascii: "B"): keys.append(.weaker)
                case UInt8(ascii: "C"): keys.append(.later)
                case UInt8(ascii: "D"): keys.append(.earlier)
                default: break
                }
            }
            i = end + 1
            continue
        }
        switch bytes[i] {
        case UInt8(ascii: "+"), UInt8(ascii: "="): keys.append(.stronger)
        case UInt8(ascii: "-"): keys.append(.weaker)
        case UInt8(ascii: "]"): keys.append(.later)
        case UInt8(ascii: "["): keys.append(.earlier)
        case UInt8(ascii: " "): keys.append(.mute)
        case UInt8(ascii: "k"): keys.append(.kickOnly)
        case UInt8(ascii: "?"), UInt8(ascii: "h"): keys.append(.help)
        case UInt8(ascii: "q"): keys.append(.quit)
        default: break
        }
        i += 1
    }
    return keys
}

let controlsHelp = "Keys: ↑/↓ strength · ←/→ earlier/later · space mute · k kicks only · ? help · q quit"

private var savedTerminal: termios?
private func restoreTerminal() {
    if var saved = savedTerminal { tcsetattr(STDIN_FILENO, TCSANOW, &saved); savedTerminal = nil }
}

final class LiveControls: @unchecked Sendable {
    private let lock = NSLock()
    private var settings: ControlSettings
    private let initial: ControlSettings
    private let finished = DispatchSemaphore(value: 0)
    private var reading = false
    init(options: Options) {
        settings = ControlSettings(level: options.level, offsetMs: options.offsetMs, kickOnly: options.kickOnly)
        initial = settings
    }
    var current: ControlSettings {
        lock.lock(); defer { lock.unlock() }
        return settings
    }
    private func handle(_ key: ControlKey) {
        lock.lock(); settings.apply(key); lock.unlock()
        if key == .help { print("\n" + controlsHelp) }
        if key == .quit { state.stop() }
    }
    /// Reads keys only from a foreground terminal; pipes, scripts and background jobs are left alone.
    func start() {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1, tcgetpgrp(STDIN_FILENO) == getpgrp() else { return }
        var mode = termios()
        guard tcgetattr(STDIN_FILENO, &mode) == 0 else { return }
        savedTerminal = mode
        atexit { restoreTerminal() } // fail() exits without unwinding.
        // ISIG stays on, so Ctrl-C still works. Suspending would strand the terminal in this mode.
        mode.c_lflag &= ~tcflag_t(ICANON | ECHO)
        withUnsafeMutableBytes(of: &mode.c_cc) {
            // 0xFF is Darwin's _POSIX_VDISABLE, which Swift doesn't import.
            $0[Int(VSUSP)] = 0xFF; $0[Int(VDSUSP)] = 0xFF
            $0[Int(VMIN)] = 1; $0[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &mode) == 0 else { savedTerminal = nil; return }
        print(controlsHelp)
        reading = true
        DispatchQueue(label: "beatpad.keys", qos: .userInitiated).async {
            defer { self.finished.signal() }
            var bytes = [UInt8](repeating: 0, count: 64)
            while !stopRequested {
                var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 100)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                let count = ready < 0 ? -1 : read(STDIN_FILENO, &bytes, bytes.count)
                if count <= 0 { return }
                for key in controlKeys(Array(bytes[..<count])) { self.handle(key) }
            }
        }
    }
    /// Call after state.stop(). Restores the terminal and shows how to reuse changed settings.
    func finish() {
        guard reading else { return }
        finished.wait(); reading = false
        restoreTerminal()
        var final = current; final.muted = false
        if final != initial { print("To reuse these settings: \(final.flags)") }
    }
}

// MARK: - Status line

private func columns(_ character: Character) -> Int {
    // Conservative: CJK and emoji (possible in app names) take two terminal columns.
    character.unicodeScalars.contains { (0x1100...0x115F).contains($0.value) || (0x2E80...0xD7A3).contains($0.value)
        || (0xF900...0xFAFF).contains($0.value) || (0xFF00...0xFF60).contains($0.value) || $0.value >= 0x1F000 } ? 2 : 1
}
/// Joins the parts that fit, skipping any that don't, so order them by importance. Never reaches the last column, which would wrap.
func fitStatus(_ parts: [String], width: Int) -> String {
    var line = "", used = 0
    for part in parts {
        let text = line.isEmpty ? part : " · " + part
        let size = text.reduce(0) { $0 + columns($1) }
        if used + size < width { line += text; used += size; continue }
        if line.isEmpty {
            for character in text {
                if used + columns(character) >= width { break }
                line.append(character); used += columns(character)
            }
        }
    }
    return line
}
func printStatus(_ parts: [String]) {
    var size = winsize()
    if isatty(STDOUT_FILENO) == 1 {
        let known = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0
        print("\r" + fitStatus(parts, width: known ? Int(size.ws_col) : 80) + "\u{1B}[K", terminator: "")
    } else { print("\r" + parts.joined(separator: " · ") + "   ", terminator: "") }
    fflush(stdout)
}

// MARK: - One copy at a time

/// Takes an exclusive lock, held until the returned descriptor closes or the process exits, however it exits.
/// Returns nil if another holder exists, and -1 if locking is unavailable (which must not block playback).
func acquireInstanceLock(path: String) -> Int32? {
    let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { return -1 }
    if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
    let busy = errno == EWOULDBLOCK
    close(descriptor)
    return busy ? nil : -1
}
func requireSingleInstance() {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("com.ufdmedia.beatpad.lock").path
    if acquireInstanceLock(path: path) == nil {
        fail("Two copies would drive the trackpad at once. Stop the other one first (q or Ctrl-C in its window).",
             headline: "beatpad is already running.")
    }
}
