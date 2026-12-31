import CryptoKit
import Foundation

/// Downloads and locates the TinyASR model files the ASR sidecar runs on.
///
/// Each recognizer covers a small language group in ~30–38 MB, so the app
/// ships with none of them: on first launch it fetches the two shared models
/// plus one recognizer (~40 MB) and is ready to dictate, then pulls the rest
/// of the menu's languages in the background.
enum ModelManager {
    /// A file in the TinyASR HuggingFace repo. `sha256` is the LFS object id,
    /// so a download is verified rather than trusted to have arrived intact.
    struct File: Sendable {
        let name: String
        let sha256: String
        let byteCount: Int64

        var remoteURL: URL {
            URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(ModelManager.revision)/models/\(name)")!
        }

        var installedURL: URL { ModelManager.directory.appendingPathComponent(name) }
        var isInstalled: Bool { FileManager.default.fileExists(atPath: installedURL.path) }

        /// A recognizer is named after the languages it covers.
        var languages: [String] {
            name.replacingOccurrences(of: ".tzf.gz", with: "").split(separator: "-").map(String.init)
        }
    }

    /// Pinned so the files always match the checksums below and the vendored
    /// library version (RustSidecar/vendor/tinyasr).
    static let revision = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"

    /// Voice activity detection and spoken-language identification, shared by
    /// every recognizer.
    static let shared = [
        File(name: "silero_vad.onnx.gz", sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13", byteCount: 1_936_861),
        File(name: "tinylid.bin.gz", sha256: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876", byteCount: 3_877_996),
    ]

    /// The recognizers behind `Prefs.supportedLanguages`. Where a language is
    /// in two files (English), the first one listed is used — the same one
    /// the sidecar picks, which sorts by file name.
    static let recognizers = [
        File(name: "en-es-it-pt.tzf.gz", sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20", byteCount: 32_201_841),
        File(name: "fr-de.tzf.gz", sha256: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226", byteCount: 32_274_593),
        File(name: "nl-sv-no-da-is-af.tzf.gz", sha256: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234", byteCount: 38_278_216),
        File(name: "he.tzf.gz", sha256: "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365", byteCount: 37_799_563),
        File(name: "ar.tzf.gz", sha256: "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3", byteCount: 31_288_180),
        File(name: "en-ru-uk.tzf.gz", sha256: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53", byteCount: 33_400_935),
        File(name: "zh.tzf.gz", sha256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59", byteCount: 37_248_428),
        File(name: "ja.tzf.gz", sha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7", byteCount: 38_764_152),
        File(name: "ko.tzf.gz", sha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0", byteCount: 37_771_646),
        File(name: "hi-mr-ur.tzf.gz", sha256: "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed", byteCount: 31_845_582),
    ]

    enum ModelError: Error, LocalizedError {
        case checksumMismatch(expected: String, actual: String)
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch:
                return "Downloaded model failed its integrity check"
            case .httpStatus(let code):
                return "Model download failed (HTTP \(code))"
            }
        }
    }

    /// `~/Library/Application Support/MacVibe/models/`.
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MacVibe/models", isDirectory: true)
    }

    /// The recognizer for a language code; "auto" (or anything unknown) gets
    /// the first one, so there is always something to dictate with.
    static func recognizer(for language: String) -> File {
        recognizers.first { $0.languages.contains(language) } ?? recognizers[0]
    }

    /// What must be on disk before the first dictation in `language`.
    static func essentials(for language: String) -> [File] {
        shared + [recognizer(for: language)]
    }

    /// Downloads whichever of `files` are missing, one after another.
    /// `onProgress` receives 0…1 across all of them and fires only while
    /// something is actually downloading.
    static func ensureInstalled(
        _ files: [File],
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let missing = files.filter { !$0.isInstalled }
        guard !missing.isEmpty else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let total = Double(missing.reduce(0) { $0 + $1.byteCount })
        var done = 0.0
        for file in missing {
            let before = done
            NSLog("ModelManager: downloading %@ (%.0f MB)", file.name, Double(file.byteCount) / 1e6)
            let downloaded = try await Downloader(file: file) { fraction in
                onProgress((before + fraction * Double(file.byteCount)) / total)
            }.run()

            // Verify before we install. A truncated or tampered file would
            // otherwise sit in Application Support and fail confusingly at
            // load time on every subsequent launch.
            let digest = try sha256(of: downloaded)
            guard digest == file.sha256 else {
                try? FileManager.default.removeItem(at: downloaded)
                throw ModelError.checksumMismatch(expected: file.sha256, actual: digest)
            }

            // Move into place only once verified: the sidecar treats every
            // recognizer in the directory as usable.
            try? FileManager.default.removeItem(at: file.installedURL)
            try FileManager.default.moveItem(at: downloaded, to: file.installedURL)
            done += Double(file.byteCount)
        }
    }

    /// Versions before 0.2 ran on a 1.6 GB whisper.cpp model in this same
    /// directory; nothing reads it any more.
    static func removeLegacyModels() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("ggml-") && name.hasSuffix(".bin") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            NSLog("ModelManager: removed legacy model %@", name)
        }
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// URLSession download wrapped for async/await, with resume across attempts.
///
/// Transfers over a flaky connection fail sometimes, so we hold onto the
/// resume data and continue from where we stopped.
private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let file: ModelManager.File
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)

    /// Where a completed download is parked before checksumming. Not the final
    /// install path — see `ModelManager.ensureInstalled`.
    private let stagingURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("macvibe-model-\(UUID().uuidString).part")

    init(file: ModelManager.File, onProgress: @escaping @Sendable (Double) -> Void) {
        self.file = file
        self.onProgress = onProgress
    }

    func run(maxAttempts: Int = 3) async throws -> URL {
        // The session holds its delegate (us) until it is invalidated.
        defer { session.finishTasksAndInvalidate() }
        var resumeData: Data?
        var lastError: Error?

        for attempt in 1...maxAttempts {
            do {
                return try await attemptDownload(resumeData: resumeData)
            } catch {
                lastError = error
                // `NSURLSessionDownloadTaskResumeData` is present only when the
                // server supports ranged requests and the failure was
                // recoverable; otherwise we restart from zero.
                resumeData = (error as NSError)
                    .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                NSLog("ModelManager: download attempt %d/%d failed (%@)%@",
                      attempt, maxAttempts, error.localizedDescription,
                      resumeData != nil ? " — will resume" : "")
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    private func attemptDownload(resumeData: Data?) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let task = resumeData.map { session.downloadTask(withResumeData: $0) }
                ?? session.downloadTask(with: file.remoteURL)
            task.resume()
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // A resumed task reports the *expected* total for the whole file, but
        // some servers report -1; fall back to the size we pinned.
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : file.byteCount
        onProgress(min(1.0, Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // `location` is deleted as soon as this method returns, so the move
        // has to happen here rather than in the completion handler.
        if let response = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(response.statusCode) {
            finish(.failure(ModelManager.ModelError.httpStatus(response.statusCode)))
            return
        }
        do {
            try? FileManager.default.removeItem(at: stagingURL)
            try FileManager.default.moveItem(at: location, to: stagingURL)
            finish(.success(stagingURL))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error { finish(.failure(error)) }
    }
}
