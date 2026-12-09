import AVFoundation
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Gravador de voz (locução) em .m4a
@MainActor @Observable
final class VoiceRecorder {
    var isRecording = false
    var elapsed: Double = 0

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    func start() async -> Bool {
        let allowed = await AVAudioApplication.requestRecordPermission()
        guard allowed else { return false }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]
            let r = try AVAudioRecorder(url: url, settings: settings)
            guard r.record() else { return false }
            recorder = r
            fileURL = url
            isRecording = true
            elapsed = 0
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    self?.elapsed = self?.recorder?.currentTime ?? 0
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Para a gravação e devolve o arquivo temporário.
    func stop() -> URL? {
        ticker?.cancel()
        recorder?.stop()
        recorder = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return fileURL
    }
}
