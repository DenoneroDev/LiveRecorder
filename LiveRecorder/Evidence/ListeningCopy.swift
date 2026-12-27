import Foundation
import AVFoundation

/// Schreibt einen exakt zugeschnittenen, verlustfreien Zeitraum (ALAC/M4A) aus mehreren Segment-Dateien.
enum ListeningCopy {
    struct Part {
        var url: URL
        var startOffset: Double
        var duration: Double
    }

    static func write(parts: [Part], to out: URL) throws {
        try? FileManager.default.removeItem(at: out)
        var file: AVAudioFile?
        for part in parts {
            let src = try AVAudioFile(forReading: part.url)
            let fmt = src.processingFormat
            if file == nil {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatAppleLossless,
                    AVSampleRateKey: fmt.sampleRate,
                    AVNumberOfChannelsKey: Int(fmt.channelCount),
                    AVEncoderBitDepthHintKey: 16,
                ]
                file = try AVAudioFile(forWriting: out, settings: settings, commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
            }
            let rate = fmt.sampleRate
            src.framePosition = min(src.length, max(0, AVAudioFramePosition(part.startOffset * rate)))
            var remaining = AVAudioFramePosition(part.duration * rate)
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000) else { continue }
            while remaining > 0, src.framePosition < src.length {
                let n = AVAudioFrameCount(min(AVAudioFramePosition(buf.frameCapacity), remaining))
                try src.read(into: buf, frameCount: n)
                if buf.frameLength == 0 { break }
                try file?.write(from: buf)
                remaining -= AVAudioFramePosition(buf.frameLength)
            }
        }
        file = nil
        guard FileManager.default.fileExists(atPath: out.path) else { throw DriveError.invalid("Hörkopie konnte nicht erzeugt werden.") }
    }
}
