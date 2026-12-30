import AVFoundation
import Foundation
import Speech

public enum VideoAudioError: Error, LocalizedError {
    case noAudioTrack(URL)
    case readerFailed(String)
    case speechRecognizerUnavailable
    case speechPermissionDenied
    case transcriptionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack(let url):
            return "No audio track found in \(url.lastPathComponent)"
        case .readerFailed(let reason):
            return "AVAssetReader failed: \(reason)"
        case .speechRecognizerUnavailable:
            return "On-device Speech recognizer is unavailable for the current locale."
        case .speechPermissionDenied:
            return "Speech Recognition permission was not granted."
        case .transcriptionFailed(let reason):
            return "On-device transcription failed: \(reason)"
        }
    }
}

/// Extracts 16kHz mono 16-bit PCM WAV audio natively via AVAssetReader (zero ffmpeg dependency).
public enum VideoAudioExtractor {
    public static func extract16kHzMonoWAV(from videoURL: URL, to destinationURL: URL) async throws {
        let asset = AVURLAsset(url: videoURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = audioTracks.first else {
            throw VideoAudioError.noAudioTrack(videoURL)
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        reader.add(output)

        guard reader.startReading() else {
            throw VideoAudioError.readerFailed(reader.error?.localizedDescription ?? "unable to start reader")
        }

        var pcmData = Data()
        while let sampleBuffer = output.copyNextSampleBuffer() {
            if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var length = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
                   let ptr = dataPointer, length > 0 {
                    pcmData.append(UnsafeBufferPointer(start: ptr, count: length))
                }
            }
        }

        if reader.status == .failed {
            throw VideoAudioError.readerFailed(reader.error?.localizedDescription ?? "reader error")
        }

        let wavData = wrapWAVHeader(pcmData: pcmData, sampleRate: 16_000, channels: 1, bitsPerSample: 16)
        try wavData.write(to: destinationURL, options: .atomic)
    }

    private static func wrapWAVHeader(pcmData: Data, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        var header = Data()
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        header.append("RIFF".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: chunkSize.littleEndian) { Data($0) })
        header.append("WAVE".data(using: .ascii)!)
        header.append("fmt ".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) }) // PCM
        header.append(withUnsafeBytes(of: channels.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: blockAlign.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: bitsPerSample.littleEndian) { Data($0) })
        header.append("data".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
        header.append(pcmData)
        return header
    }
}

/// Strictly on-device Speech recognizer (never sends audio to external servers).
public enum SpeechTranscriber {
    public static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    public static func transcribeVideo(at videoURL: URL, locale: Locale = .current) async throws -> String {
        let tempWAV = FileManager.default.temporaryDirectory
            .appendingPathComponent("lensvault-audio-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWAV) }

        try await VideoAudioExtractor.extract16kHzMonoWAV(from: videoURL, to: tempWAV)
        return try await transcribeAudioFile(at: tempWAV, locale: locale)
    }

    public static func transcribeAudioFile(at audioURL: URL, locale: Locale = .current) async throws -> String {
        let authorized = await requestAuthorization()
        guard authorized else {
            throw VideoAudioError.speechPermissionDenied
        }

        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw VideoAudioError.speechRecognizerUnavailable
        }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !resumed else { return }
                if let error {
                    resumed = true
                    continuation.resume(throwing: VideoAudioError.transcriptionFailed(error.localizedDescription))
                    return
                }
                if let result, result.isFinal {
                    resumed = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }
    }
}
