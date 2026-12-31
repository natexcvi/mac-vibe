import Foundation

/// Line-delimited JSON bridge to the ASR sidecar (RustSidecar/src/main.rs).
///
/// Audio is streamed while the user is still talking, so the sidecar can send
/// back the text as it forms:
///
///   -> {"cmd":"start","id":"<uuid>","language":"auto","candidates":[…],"hotwords":[…]}
///   -> {"cmd":"audio","pcm":"<base64 of 16 kHz mono s16le>"}
///   -> {"cmd":"finish"}
///   <- {"type":"status","state":"ready|error", ...}
///   <- {"type":"partial","id":"<uuid>","text":"..."}
///   <- {"type":"transcription","id":"<uuid>","text":"...","detected_language":"en"}
///   <- {"type":"error","id":"<uuid>","error":"..."}
///
/// Marked `@unchecked Sendable`: all mutable state is touched only from `queue`.
final class TranscriptionService: @unchecked Sendable {
    enum ServiceError: Error, LocalizedError {
        case notLaunched
        case sidecarFailed(String)

        var errorDescription: String? {
            switch self {
            case .notLaunched: return "Transcription sidecar not running"
            case .sidecarFailed(let msg): return msg
            }
        }
    }

    struct Result {
        let text: String
        /// The language the audio was heard to be in, independent of any
        /// pinned language. Nil if there was no speech.
        let detectedLanguage: String?
    }

    var onStatusChange: ((String) -> Void)?
    /// Live text of the dictation in progress. Called on a background queue.
    var onPartial: ((String) -> Void)?

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var buffer = Data()
    private let queue = DispatchQueue(label: "com.libman.macvibe.transcription", qos: .userInitiated)

    /// The dictation being streamed, its outcome if that arrived before
    /// `finish()` asked for it, and whoever is waiting in `finish()`.
    private var currentID: String?
    private var outcome: Swift.Result<Result, Error>?
    private var waiter: CheckedContinuation<Result, Error>?

    func launch(modelDirectory: URL) {
        queue.async { [weak self] in self?.launchInternal(modelDirectory: modelDirectory) }
    }

    private func launchInternal(modelDirectory: URL) {
        guard process == nil else { return }

        // Bundled at <App>/Contents/MacOS/macvibe-asr — helper executables
        // must live under Contents/MacOS to satisfy code-signing and
        // notarization. For dev runs against the source tree, fall back to the
        // cargo build directory.
        let sidecarBin: URL = {
            if let bundled = Bundle.main.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent("macvibe-asr"),
               FileManager.default.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
            let dev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("RustSidecar/target/release/macvibe-asr")
            return dev
        }()

        guard FileManager.default.isExecutableFile(atPath: sidecarBin.path) else {
            NSLog("TranscriptionService: sidecar binary missing at \(sidecarBin.path)")
            onStatusChange?("sidecar missing")
            return
        }

        let proc = Process()
        proc.executableURL = sidecarBin
        proc.arguments = []

        var env = ProcessInfo.processInfo.environment
        env["MACVIBE_MODEL_DIR"] = modelDirectory.path
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.queue.async { self?.consumeStdout(data) }
        }

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                NSLog("sidecar: %@", String(line))
            }
        }

        proc.terminationHandler = { [weak self] _ in
            self?.queue.async {
                self?.settle(.failure(ServiceError.sidecarFailed("sidecar exited")))
                self?.process = nil
                self?.stdinHandle = nil
                self?.onStatusChange?("sidecar exited")
            }
        }

        do {
            try proc.run()
            process = proc
            stdinHandle = inPipe.fileHandleForWriting
        } catch {
            NSLog("TranscriptionService: failed to launch sidecar: \(error)")
            onStatusChange?("sidecar failed to launch")
        }
    }

    private func consumeStdout(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }
            handleMessage(obj)
        }
    }

    private func handleMessage(_ obj: [String: Any]) {
        let id = obj["id"] as? String
        switch obj["type"] as? String ?? "" {
        case "status":
            onStatusChange?(obj["state"] as? String ?? "")

        case "partial":
            if id == currentID, let text = obj["text"] as? String {
                onPartial?(text)
            }

        case "transcription":
            guard id == currentID else { return }
            if let text = obj["text"] as? String {
                settle(.success(Result(text: text, detectedLanguage: obj["detected_language"] as? String)))
            } else {
                settle(.failure(ServiceError.sidecarFailed("missing text")))
            }

        case "error":
            let msg = obj["error"] as? String ?? "unknown sidecar error"
            if id == currentID {
                settle(.failure(ServiceError.sidecarFailed(msg)))
            } else {
                NSLog("sidecar error (unbound): %@", msg)
            }

        default:
            break
        }
    }

    /// Records how the current dictation ended, handing it to `finish()` if
    /// that is already waiting.
    private func settle(_ result: Swift.Result<Result, Error>) {
        guard currentID != nil else { return }
        if let waiter = waiter {
            self.waiter = nil
            currentID = nil
            waiter.resume(with: result)
        } else {
            outcome = result
        }
    }

    private func send(_ payload: [String: Any]) {
        guard let handle = stdinHandle,
              let data = try? JSONSerialization.data(withJSONObject: payload) else {
            settle(.failure(ServiceError.notLaunched))
            return
        }
        do {
            try handle.write(contentsOf: data + [0x0A])
        } catch {
            settle(.failure(error))
        }
    }

    /// Starts a dictation. Follow with `append(_:)` for each chunk of audio
    /// and `finish()` for the text.
    func begin() {
        let id = UUID().uuidString
        let payload: [String: Any] = [
            "cmd": "start",
            "id": id,
            "language": Prefs.language,
            // In "auto" the sidecar chooses among these, not among every
            // language its model files happen to include.
            "candidates": Prefs.supportedLanguages.map(\.code).filter { $0 != "auto" },
            "hotwords": Hotwords.current(),
        ]
        queue.async {
            self.currentID = id
            self.outcome = nil
            self.send(payload)
        }
    }

    /// 16 kHz mono 16-bit PCM.
    func append(_ pcm: Data) {
        queue.async {
            guard self.currentID != nil, self.outcome == nil else { return }
            self.send(["cmd": "audio", "pcm": pcm.base64EncodedString()])
        }
    }

    /// Ends the dictation and returns its full-context transcription.
    func finish() async throws -> Result {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard self.currentID != nil else {
                    cont.resume(throwing: ServiceError.notLaunched)
                    return
                }
                if let outcome = self.outcome {
                    self.currentID = nil
                    cont.resume(with: outcome)
                    return
                }
                self.waiter = cont
                self.send(["cmd": "finish"])
            }
        }
    }

    func shutdown() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let handle = self.stdinHandle {
                let bye = try? JSONSerialization.data(withJSONObject: ["cmd": "shutdown"])
                if let bye = bye {
                    try? handle.write(contentsOf: bye)
                    try? handle.write(contentsOf: Data([0x0A]))
                }
            }
            self.process?.terminate()
        }
    }
}
