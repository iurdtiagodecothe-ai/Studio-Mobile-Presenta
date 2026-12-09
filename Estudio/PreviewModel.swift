import AVFoundation
import Observation

/// Player de pré-visualização: toca a mesma linha do tempo que será exportada.
@MainActor @Observable
final class PreviewModel {
    let player = AVPlayer()
    var time: Double = 0
    var duration: Double = 0
    var isPlaying = false
    var error: String?
    var busy = false

    @ObservationIgnored private var observer: Any?

    init() {
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10),
            queue: .main
        ) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.time = t.seconds.isFinite ? t.seconds : 0
                self.isPlaying = self.player.rate > 0
            }
        }
    }

    func reload(_ project: Project) async {
        let keep = player.currentTime()
        player.pause()
        isPlaying = false
        busy = true
        defer { busy = false }
        do {
            let built = try await Compositor.build(project, forExport: false)
            let item = AVPlayerItem(asset: built.composition)
            item.videoComposition = built.video
            item.audioMix = built.audioMix
            player.replaceCurrentItem(with: item)
            duration = built.duration
            error = nil
            if keep.isValid, keep.seconds < built.duration {
                await player.seek(to: keep, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } catch {
            player.replaceCurrentItem(with: nil)
            duration = 0
            time = 0
            self.error = (error as? LocalizedError)?.errorDescription
        }
    }

    func reloadAudio(_ project: Project) async {
        let keep = player.currentTime()
        player.pause()
        isPlaying = false
        busy = true
        defer { busy = false }
        do {
            let built = try await AudioCompositor.build(project)
            let item = AVPlayerItem(asset: built.composition)
            item.audioMix = built.mix
            player.replaceCurrentItem(with: item)
            duration = built.duration
            error = nil
            if keep.isValid, keep.seconds < built.duration {
                await player.seek(to: keep, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } catch {
            player.replaceCurrentItem(with: nil)
            duration = 0
            time = 0
            self.error = (error as? LocalizedError)?.errorDescription
        }
    }

    func toggle() {
        if player.rate > 0 {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0, time >= duration - 0.1 {
                player.seek(to: .zero)
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        )
        time = seconds
    }
}
