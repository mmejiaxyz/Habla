#if os(macOS)
import Foundation

/// Libra TTS ("Nina") via a long-running Python worker (`Tools/libra/libra_worker.py`) on the
/// GPU with MLX (Apple silicon). Sentences asked for while a batch is being voiced are gathered
/// into the next batch: on an M3 Pro one by one is ~4× real time, a batch of 16 ~12×.
/// A sentence's take varies a little with its batch (GPU arithmetic); the cache keeps the take it got.
public actor LibraEngine: TTSEngine {
    public nonisolated let name = "libra"
    public nonisolated let cacheVersion = "libra-0.1.1-a29b9e6-documentary-fast"
    public nonisolated let modelDescription = LibraEngine.model
    public nonisolated let parallelism = 16

    /// Stamped on every chapter Nina narrates (keep in step with Tools/libra/install-libra.sh).
    /// Includes the delivery: chapters read another way get "Re-narrate with Nina".
    public static let model = "Libra TTS 0.1.1 · documentary, quickly"
    /// How Nina reads: Libra's "documentary" style at its fast pace, close to Kokoro Heart's
    /// pace (the user's pick, 2026-12-01; plain Nina is 25% slower than Heart).
    static let style = "documentary", pace = "fast"
    /// Habla's voice ids for Libra voices: "libra_nina" → Libra's "nina".
    public static let voicePrefix = "libra_"
    public static func speaks(_ voiceID: String) -> Bool { voiceID.hasPrefix(voicePrefix) }

    public struct Configuration: Sendable {
        public var python: URL
        public var worker: URL
        public var model: URL

        public init(python: URL, worker: URL, model: URL) {
            self.python = python; self.worker = worker; self.model = model
        }

        /// Layout produced by `Tools/libra/install-libra.sh`.
        public init(toolsDirectory dir: URL) {
            self.init(python: dir.appendingPathComponent(".venv/bin/python"),
                      worker: dir.appendingPathComponent("libra_worker.py"),
                      model: dir.appendingPathComponent("model", isDirectory: true))
        }

        /// The files that must be there before the worker can start.
        public var requiredFiles: [URL] {
            [python, worker] + ["config.json", "tokenizer.json", "model.safetensors", "codec.safetensors"]
                .map { model.appendingPathComponent($0) }
        }
    }

    private struct Pending {
        var text: String
        var voice: String
        var continuation: CheckedContinuation<SpeechAudio, Error>
    }

    private let config: Configuration
    private var process: Process?
    private var stdin: FileHandle?
    private var lines: LibraLines?
    private var availableVoices: [String] = []
    private let scratch: URL
    private var pending: [Pending] = []
    private var draining = false

    public init(configuration: Configuration) {
        config = configuration
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("habla-libra-\(UUID().uuidString)")
    }

    public func voices() async throws -> [String] {
        try await start()
        return availableVoices.map { Self.voicePrefix + $0 }
    }

    public func synthesize(_ text: String, voice: VoiceInfo) async throws -> SpeechAudio {
        let id = voice.voiceID
        let libraVoice = Self.speaks(id) ? String(id.dropFirst(Self.voicePrefix.count)) : id
        return try await withCheckedThrowingContinuation { c in
            pending.append(Pending(text: text, voice: libraVoice, continuation: c))
            if !draining {
                draining = true
                Task { await self.drain() }
            }
        }
    }

    /// Voices what is waiting, a batch at a time, until nothing is.
    private func drain() async {
        while !pending.isEmpty {
            // Let the sentences the narration is about to ask for join this batch.
            if pending.count < parallelism { try? await Task.sleep(nanoseconds: 30_000_000) }
            let batch = Array(pending.prefix(parallelism))
            pending.removeFirst(batch.count)
            do {
                let audio = try await voice(batch)
                for (p, a) in zip(batch, audio) { p.continuation.resume(with: a) }
            } catch {
                for p in batch { p.continuation.resume(throwing: error) }
            }
        }
        draining = false
    }

    private func voice(_ batch: [Pending]) async throws -> [Result<SpeechAudio, Error>] {
        try await start()
        let outs = batch.map { _ in scratch.appendingPathComponent("\(UUID().uuidString).f32") }
        defer { for u in outs { try? FileManager.default.removeItem(at: u) } }
        let items: [[String: Any]] = zip(batch, outs).map { p, out in
            ["text": p.text, "voice": p.voice, "lang": "en", "style": Self.style, "pace": Self.pace, "out": out.path]
        }
        var line = try JSONSerialization.data(withJSONObject: ["batch": items])
        line.append(0x0A)
        do { try stdin?.write(contentsOf: line) }
        catch { await stop(); throw TTSError.synthesisFailed("Nina's voice engine stopped") }

        // Watchdog: a worker that hangs is killed, which ends the wait below.
        let proc = process
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            if !Task.isCancelled { proc?.terminate() }
        }
        defer { watchdog.cancel() }
        guard let reply = try await nextMessage() else {
            await stop()
            throw TTSError.synthesisFailed("Nina's voice engine exited")
        }
        guard reply["ok"] as? Bool == true, let results = reply["results"] as? [[String: Any]], results.count == batch.count else {
            throw TTSError.synthesisFailed(reply["error"] as? String ?? "unknown error")
        }
        let rate = (reply["sample_rate"] as? NSNumber)?.doubleValue ?? 24_000
        return zip(results, outs).map { r, out in
            guard r["ok"] as? Bool == true else {
                return .failure(TTSError.synthesisFailed(r["error"] as? String ?? "unknown error"))
            }
            do {
                let data = try Data(contentsOf: out)
                return .success(SpeechAudio(samples: data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, sampleRate: rate))
            } catch { return .failure(error) }
        }
    }

    public func shutdown() async {
        await stop()
        let waiting = pending
        pending = []
        for p in waiting { p.continuation.resume(throwing: CancellationError()) }
    }

    private func stop() async {
        try? stdin?.close()
        process?.terminate()
        process = nil; stdin = nil; lines = nil
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Loading the model and preparing the GPU takes a while the first time.
    public static var startTimeout: TimeInterval = 180

    private var starting: Task<Void, Error>?

    /// Starts the worker once, however many callers ask at the same time.
    private func start() async throws {
        if let starting { return try await starting.value }
        if process?.isRunning == true { return }
        let t = Task { try await self.launch() }
        starting = t
        defer { starting = nil }
        try await t.value
    }

    private func launch() async throws {
        signal(SIGPIPE, SIG_IGN)   // a dead worker must not take the app down with it
        let fm = FileManager.default
        if let missing = config.requiredFiles.first(where: { !fm.fileExists(atPath: $0.path) }) {
            throw TTSError.engineUnavailable("\(missing.lastPathComponent) missing at \(missing.path) — install Nina's voice again")
        }
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = config.python
        p.arguments = ["-I", config.worker.path, "--model", config.model.path]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"   // everything is installed: never reach the network
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        let logURL = config.worker.deletingLastPathComponent().appendingPathComponent("worker.log")
        if ((try? fm.attributesOfItem(atPath: logURL.path)[.size] as? Int) ?? 0) > 1_000_000 {
            try? fm.removeItem(at: logURL)
        }
        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        let log = try? FileHandle(forWritingTo: logURL)
        _ = try? log?.seekToEnd()
        try? log?.write(contentsOf: Data("\n--- worker started \(Date().formatted(.iso8601)) ---\n".utf8))
        p.standardError = log ?? FileHandle.nullDevice
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
        lines = LibraLines(outPipe.fileHandleForReading)

        let starting = p
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.startTimeout * 1_000_000_000))
            if !Task.isCancelled { starting.terminate() }
        }
        defer { watchdog.cancel() }
        guard let ready = try await nextMessage(), ready["ready"] as? Bool == true else {
            await stop()
            throw TTSError.engineUnavailable("Nina's voice didn't start. Try installing it again.")
        }
        availableVoices = ready["voices"] as? [String] ?? []
    }

    private func nextMessage() async throws -> [String: Any]? {
        while let line = try await lines?.next() {
            if let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] { return obj }
        }
        return nil
    }
}

/// Owns the async line iterator outside the actor (iterators are mutated across awaits).
private final class LibraLines: @unchecked Sendable {
    private var iterator: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator
    init(_ handle: FileHandle) { iterator = handle.bytes.lines.makeAsyncIterator() }
    func next() async throws -> String? { try await iterator.next() }
}
#endif
