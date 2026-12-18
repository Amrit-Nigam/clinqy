import AVFoundation
import ObjCCatch

/// Owned only while the Realtime mic button is on. No recording files are created.
@MainActor final class LiveMicrophone {
    static let shared = LiveMicrophone()
    private var engine: AVAudioEngine?
    private var generation: UUID?
    private var watchdog: Task<Void, Never>?
    var active: Bool { generation != nil }

    func stop() {
        generation = nil
        watchdog?.cancel()
        watchdog = nil
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
    }

    func start(send: @escaping (Data) -> Void, ended: @escaping (String) -> Void) {
        guard !Voice.shared.busy, !Safety.screenLocked else { ended("Microphone unavailable."); return }
        let id = UUID()
        generation = id
        ReplySpeaker.shared.stop()
        watchdog = Task {
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard generation == id else { return }
            guard allowed, !Safety.screenLocked else { stop(); ended("Check microphone permission."); return }
            let inputEngine = AVAudioEngine()
            let input = inputEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0, let converter = LivePCM(format) else {
                stop(); ended("No compatible microphone."); return
            }
            var error: Error?
            var installed = false
            let exception = ObjCCatch {
                input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    let bytes = converter.convert(buffer)
                    Task { @MainActor in
                        guard self.generation == id else { return }
                        guard let bytes, !Safety.screenLocked else { self.stop(); ended("Microphone stopped."); return }
                        if !bytes.isEmpty { send(bytes) }
                    }
                }
                installed = true
                inputEngine.prepare()
                do { try inputEngine.start() } catch let cause { error = cause }
            }
            guard exception == nil, error == nil else {
                if installed { input.removeTap(onBus: 0) }
                stop(); ended("Couldn’t start the microphone."); return
            }
            engine = inputEngine
            for _ in 0..<90 {
                try? await Task.sleep(for: .seconds(1))
                guard generation == id else { return }
                if !inputEngine.isRunning || Safety.screenLocked { break }
            }
            stop()
            ended("Mic off. Tap to speak again.")
        }
    }
}

/// AVAudioEngine serializes calls to one installed tap.
final class LivePCM: @unchecked Sendable {
    private let converter: AVAudioConverter
    init?(_ source: AVAudioFormat) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: format) else { return nil }
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard buffer.format == converter.inputFormat else { return nil }
        let capacity = ceil(Double(buffer.frameLength) * 24000 / buffer.format.sampleRate) + 512
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(capacity)) else { return nil }
        var given = false
        var error: NSError?
        let failure = ObjCCatch {
            self.converter.convert(to: out, error: &error) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return buffer
            }
        }
        guard failure == nil, error == nil, let pcm = out.int16ChannelData else { return nil }
        return Data(bytes: pcm[0], count: Int(out.frameLength) * 2)
    }
}
