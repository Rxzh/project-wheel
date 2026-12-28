import Foundation

/// Splits a byte stream into complete lines.
struct LineBuffer {
    private var pending = Data()

    mutating func feed(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            let lineData = pending.subdata(in: pending.startIndex..<nl)
            pending.removeSubrange(pending.startIndex...nl)
            if let s = String(data: lineData, encoding: .utf8), !s.isEmpty { lines.append(s) }
        }
        return lines
    }
}

/// Follows the local journal by polling its size (cheap, and survives truncation).
final class LocalJournal {
    private let url = AppConfig.dir.appendingPathComponent("events.jsonl")
    private var offset: UInt64 = 0
    private var buffer = LineBuffer()
    private let onLine: (String) -> Void

    init(onLine: @escaping (String) -> Void) { self.onLine = onLine }

    func poll() {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        if size < offset { offset = 0; buffer = LineBuffer() }  // truncated or rotated
        if offset == 0 && size > 2_000_000 { offset = size - 2_000_000 }  // only replay the tail
        guard size > offset else { return }
        try? fh.seek(toOffset: offset)
        let data = fh.readDataToEndOfFile()
        offset += UInt64(data.count)
        for line in buffer.feed(data) { onLine(line) }
    }
}

/// Follows a remote machine's journal through `ssh host tail -F`, reconnecting forever.
final class RemoteJournal {
    let host: String
    private let onLine: (String) -> Void
    private let onState: (Bool) -> Void
    private var process: Process?
    private var buffer = LineBuffer()
    private var stopped = false
    private var restarting = false
    private var retry = 0  // a pending retry only fires if no restart came since

    private func retryLater() {
        retry += 1
        let mine = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if let self, mine == self.retry { self.start() }
        }
    }

    /// Runs in the remote login shell (bash, including Git Bash on Windows):
    /// streams the journal, and every few seconds a snapshot of the session
    /// registry, one JSON object per line, closed by PW_REG_END.
    static let registrySnapshot =
        "for f in ~/.claude/sessions/*.json; do [ -f \"$f\" ] && cat \"$f\" && echo; done; "
        + "for f in ~/.project-wheel/agy-sessions/*.json ~/.project-wheel/codex-sessions/*.json; do [ -f \"$f\" ] || continue; "
        + "pid=$(sed -nE 's/.*\"pid\" *: *([0-9]+).*/\\1/p' \"$f\"); "
        + "if [ -n \"$pid\" ] && [ \"$pid\" != \"0\" ]; then kill -0 \"$pid\" 2>/dev/null; "
        + "elif [ \"${f%/*}\" = \"$HOME/.project-wheel/codex-sessions\" ]; then "
        + "test -n \"$(find \"$f\" -mmin -720 -print)\"; "
        // No pid on Windows: there agy keeps its conversation's presence file
        // locked for as long as it is open, so reading it fails.
        + "elif [ -n \"$WINDIR\" ]; then l=~/.gemini/antigravity-cli/presence/$(basename \"$f\" .json).lock; "
        + "[ -f \"$l\" ] && ! head -c 1 \"$l\" >/dev/null 2>&1; "
        + "else :; fi; "
        + "if [ $? -eq 0 ]; then cat \"$f\"; echo; else rm -f \"$f\"; fi; done; "
        + "echo PW_REG_END"
    /// A single foreground loop, deliberately without a background `tail -F`:
    /// on Windows (Git Bash under OpenSSH) such a child outlives the connection.
    /// The loop ends by itself when a write to the closed connection fails.
    static let followCommand =
        "f=~/.project-wheel/events.jsonl; mkdir -p ~/.project-wheel; touch \"$f\"; echo PW_CONNECTED; "
        + "off=$(( $(wc -c < \"$f\") )); head -c \"$off\" \"$f\" | tail -n 5000; i=0; "
        + "while :; do s=$(( $(wc -c < \"$f\") )); "
        + "if [ \"$s\" -lt \"$off\" ]; then off=0; fi; "
        + "if [ \"$s\" -gt \"$off\" ]; then tail -c +$((off+1)) \"$f\" | head -c $((s-off)); off=$s; fi; "
        + "if [ $((i % 4)) -eq 0 ]; then \(registrySnapshot) || exit; fi; "
        + "i=$((i+1)); sleep 1; done"

    init(host: String, onLine: @escaping (String) -> Void, onState: @escaping (Bool) -> Void) {
        self.host = host
        self.onLine = onLine
        self.onState = onState
    }

    func start() {
        guard !stopped, process?.isRunning != true else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = [
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=20", "-o", "ServerAliveCountMax=2",
            host,
            RemoteJournal.followCommand,
        ]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        buffer = LineBuffer()
        out.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard let self, !data.isEmpty else { return }
            DispatchQueue.main.async {
                for line in self.buffer.feed(data) {
                    if line == "PW_CONNECTED" { self.onState(true) } else { self.onLine(line) }
                }
            }
        }
        p.terminationHandler = { [weak self] _ in
            out.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.onState(false)
                if self.restarting {
                    self.restarting = false
                    self.start()
                } else {
                    self.retryLater()
                }
            }
        }
        do { try p.run(); process = p } catch {
            onState(false)
            retryLater()
        }
    }

    /// Reconnect now: drops the current connection, or skips the wait before
    /// the next attempt.
    func restart() {
        if let p = process, p.isRunning {
            restarting = true
            p.terminate()
        } else {
            retry += 1
            start()
        }
    }

    func stop() {
        stopped = true
        process?.terminate()
    }
}
