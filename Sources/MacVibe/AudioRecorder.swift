import AVFoundation
import Foundation

/// Captures microphone audio and hands it over as it arrives, as 16 kHz mono
/// 16-bit PCM — the format the ASR sidecar takes.
final class AudioRecorder {
    enum RecorderError: Error {
        case converterUnavailable
    }

    private let engine = AVAudioEngine()
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
    )!

    func requestPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
    }

    /// `onAudio` is called on the audio thread with each converted chunk.
    func start(onAudio: @escaping (Data) -> Void) throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        let outputFormat = self.outputFormat

        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw RecorderError.converterUnavailable
        }
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate

        input.installTap(onBus: 0, bufferSize: 4_096, format: inputFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }

            var supplied = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            if status == .error || error != nil {
                NSLog("AudioRecorder: converter error: \(error?.localizedDescription ?? "unknown")")
                return
            }
            if out.frameLength > 0, let samples = out.int16ChannelData?[0] {
                onAudio(Data(bytes: samples, count: Int(out.frameLength) * MemoryLayout<Int16>.size))
            }
        }

        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
