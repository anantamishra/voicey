import Foundation

/// One long-lived `claude -p` process, so a dictation does not pay the ~2 s start-up of a new one.
/// It starts when you begin recording (the start-up then happens while you speak) and is replaced after
/// a few uses, after a quiet spell, or when the prompt changes. Any failure returns nil and the caller
/// falls back to a normal one-shot call.
final class ClaudeSession {
    static let shared = ClaudeSession()

    private static let maxUses = 10
    private static let idleSeconds: TimeInterval = 300

    private let gate = NSLock()          // one request at a time
    private let cond = NSCondition()     // guards buffer, results, alive
    private var proc: Process?
    private var input: FileHandle?
    private var key = ""
    private var uses = 0
    private var lastUsed = Date()
    private var buffer = Data()
    private var results: [(ok: Bool, text: String)] = []
    private var alive = false
    private var discard = 0              // replies still to come from warm-up messages

    /// Starts the process in the background if the right one isn't already running.
    func prepare(bin: String, model: String, system: String) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            gate.lock(); defer { gate.unlock() }
            let fresh = proc == nil || !alive || key != model + "\u{0}" + system || uses >= Self.maxUses
            guard ensure(bin: bin, model: model, system: system), fresh, let input else { return }
            // A throwaway request while you speak makes the first real one faster (median about 1.4 s instead of 1.9 s).
            cond.lock(); discard += 1; cond.unlock()
            let ping: [String: Any] = ["type": "user", "message": ["role": "user", "content": "<transcript>\nhello\n</transcript>"]]
            if var data = try? JSONSerialization.data(withJSONObject: ping) { data.append(10); try? input.write(contentsOf: data) }
        }
    }

    /// Sends one transcript and waits for the reply. Nil means "use the one-shot path instead".
    func ask(bin: String, model: String, system: String, user: String, timeout: TimeInterval) -> (ok: Bool, text: String)? {
        gate.lock(); defer { gate.unlock() }
        guard ensure(bin: bin, model: model, system: system), let input else { return nil }
        cond.lock(); results.removeAll(); cond.unlock()

        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": user]]
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        data.append(10)
        do { try input.write(contentsOf: data) } catch { stop(); return nil }

        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        while results.isEmpty && alive { if !cond.wait(until: deadline) { break } }
        let reply = results.first
        cond.unlock()

        guard let reply else { stop(); return nil }
        uses += 1
        if uses >= Self.maxUses { stop() } else { touch() }
        return reply
    }

    func shutdown() { gate.lock(); stop(); gate.unlock() }

    // MARK: Internals (call with `gate` held)

    private func ensure(bin: String, model: String, system: String) -> Bool {
        let wanted = model + "\u{0}" + system
        if let proc, proc.isRunning, alive, key == wanted, uses < Self.maxUses { touch(); return true }
        stop()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-p", "--model", model, "--tools", "", "--no-session-persistence", "--system-prompt", system,
                       "--strict-mcp-config", "--disable-slash-commands",
                       "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil }
            self?.received(chunk)
        }
        p.terminationHandler = { [weak self, weak p] _ in
            guard let self, let p else { return }
            self.cond.lock()
            if self.proc === p { self.alive = false }
            self.cond.broadcast(); self.cond.unlock()
        }
        do { try p.run() } catch { return false }

        cond.lock(); buffer = Data(); results.removeAll(); discard = 0; alive = true; cond.unlock()
        proc = p; input = inp.fileHandleForWriting; key = wanted; uses = 0
        touch()
        vlog("claude session started")
        return true
    }

    private func stop() {
        if let proc {
            (proc.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            try? input?.close()
            if proc.isRunning { proc.terminate() }
        }
        proc = nil; input = nil; key = ""
        cond.lock(); alive = false; cond.broadcast(); cond.unlock()
    }

    private func touch() {
        lastUsed = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.idleSeconds + 1) { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastUsed) >= Self.idleSeconds, self.gate.`try`() else { return }
            self.stop(); self.gate.unlock()
        }
    }

    private func received(_ chunk: Data) {
        cond.lock()
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 10) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let r = Self.parseResult(Data(line)) { if discard > 0 { discard -= 1 } else { results.append(r) } }
        }
        if chunk.isEmpty { alive = false }
        cond.broadcast(); cond.unlock()
    }

    /// The final reply line of the stream, if this is it.
    static func parseResult(_ line: Data) -> (ok: Bool, text: String)? {
        guard let j = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], j["type"] as? String == "result" else { return nil }
        let text = (j["result"] as? String) ?? ""
        return (!(j["is_error"] as? Bool ?? false) && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text)
    }
}
