import AVFoundation
import Speech

/// Decode a short, single-stream Telegram voice note using the Mac's audio codecs.
/// The file is local and supplied by Telegram.download. Never open media playlists or URLs.
enum TelegramNoteAudio {
    enum Failure: Error { case unsupported, tooLong, unavailable, noSpeech, timedOut }

    static func decode(_ file: URL) throws -> AVAudioPCMBuffer {
        guard file.isFileURL else { throw Failure.unsupported }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 128),
              header.starts(with: Data("OggS".utf8)),
              header.range(of: Data("OpusHead".utf8)) != nil else { throw Failure.unsupported }
        let audio = try AVAudioFile(forReading: file)
        let format = audio.processingFormat
        guard audio.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatOpus,
              (1...2).contains(format.channelCount), (8_000...48_000).contains(format.sampleRate) else {
            throw Failure.unsupported
        }
        let limit = AVAudioFrameCount(60 * format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: limit + 1) else { throw Failure.unavailable }
        try audio.read(into: buffer)
        guard buffer.frameLength > 0 else { throw Failure.noSpeech }
        guard buffer.frameLength <= limit else { throw Failure.tooLong }
        return buffer
    }
}

/// The phone cannot prompt for Mac permissions, install speech assets, use a microphone
/// or fall back to cloud recognition. Recognition is stopped on timeout and on revocation.
@MainActor
final class TelegramVoiceNote {
    private var recognition: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<String, Error>?

    static var ready: Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = Voice.recognizer(for: SpeechModel.language) else { return false }
        return recognizer.supportsOnDeviceRecognition && recognizer.isAvailable
    }

    static func transcribe(_ file: URL) async throws -> String {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = Voice.recognizer(for: SpeechModel.language), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { throw TelegramNoteAudio.Failure.unavailable }
        let buffer = try await Task.detached(priority: .userInitiated) {
            try TelegramNoteAudio.decode(file)
        }.value
        try Task.checkCancellation()
        let session = TelegramVoiceNote()
        return try await session.read(buffer, with: recognizer)
    }

    private func read(_ buffer: AVAudioPCMBuffer, with recognizer: SFSpeechRecognizer) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                if Task.isCancelled { complete(.failure(CancellationError())); return }
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.requiresOnDeviceRecognition = true
                request.shouldReportPartialResults = false
                request.addsPunctuation = true
                recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
                    let final = result?.isFinal == true ? result?.bestTranscription.formattedString : nil
                    guard final != nil || error != nil else { return }
                    Task { @MainActor in
                        if let final, !final.isEmpty { self?.complete(.success(final)) }
                        else { self?.complete(.failure(TelegramNoteAudio.Failure.noSpeech)) }
                    }
                }
                request.append(buffer)
                request.endAudio()
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(45)) } catch { return }
                    self?.complete(.failure(TelegramNoteAudio.Failure.timedOut))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.complete(.failure(CancellationError())) }
        }
    }

    private func complete(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        recognition?.cancel()
        recognition = nil
        continuation.resume(with: result)
    }
}
