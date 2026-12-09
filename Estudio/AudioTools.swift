import AVFoundation
import Observation
import AudioToolbox
import SwiftUI

// MARK: - Montagem e exportação de áudio

struct BuiltAudio {
    let composition: AVMutableComposition
    let mix: AVMutableAudioMix
    let duration: Double
}

@MainActor
enum AudioCompositor {
    private static func t(_ x: Double) -> CMTime {
        CMTime(seconds: x, preferredTimescale: 600)
    }

    static func build(_ project: Project) async throws -> BuiltAudio {
        let clips = project.tracks
        guard !clips.isEmpty else { throw ExportError.empty }

        let comp = AVMutableComposition()
        guard let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportError.failed
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        var cursor = 0.0
        var sources: [SpeechSource] = []

        for clip in clips {
            var fileName = clip.file
            if let level = clip.cleanLevel, level > 0,
               let cleaned = try? await Cleaner.cleaned(file: clip.file, level: level) {
                fileName = cleaned
            }
            let asset = AVURLAsset(url: Media.url(fileName))
            guard let src = try await asset.loadTracks(withMediaType: .audio).first else { throw ExportError.failed }
            let start = t(cursor)
            let end = t(cursor + clip.length)
            let range = CMTimeRange(start: t(clip.trimStart), duration: end - start)
            try track.insertTimeRange(range, of: src, at: start)
            sources.append(SpeechSource(file: clip.file, from: clip.trimStart, to: clip.trimEnd, at: cursor))

            let vol = Float(clip.volume)
            if clip.fadeIn > 0 {
                params.setVolumeRamp(
                    fromStartVolume: 0, toEndVolume: vol,
                    timeRange: CMTimeRange(start: start, end: t(cursor + clip.fadeIn))
                )
            } else {
                params.setVolume(vol, at: start)
            }
            if clip.fadeOut > 0 {
                params.setVolumeRamp(
                    fromStartVolume: vol, toEndVolume: 0,
                    timeRange: CMTimeRange(start: t(cursor + clip.length - clip.fadeOut), end: end)
                )
            }
            cursor += clip.length
        }

        var speech: [(Double, Double)] = []
        if project.audios.contains(where: { $0.shouldDuck }) {
            speech = await Ducking.speechWindows(sources)
        }
        let extras = try await ExtraAudio.add(project.audios, to: comp, total: cursor, speech: speech)

        let mix = AVMutableAudioMix()
        mix.inputParameters = [params] + extras
        return BuiltAudio(composition: comp, mix: mix, duration: cursor)
    }

    static func export(_ project: Project, progress: @escaping @MainActor (Float) -> Void) async throws -> URL {
        let built = try await build(project)
        let safe = project.name.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }
        let out = URL.temporaryDirectory.appending(path: (safe.isEmpty ? "Audio" : safe) + ".m4a")
        try? FileManager.default.removeItem(at: out)

        guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw ExportError.failed
        }
        session.outputURL = out
        session.outputFileType = .m4a
        session.audioMix = built.mix

        let poll = Task { @MainActor in
            while !Task.isCancelled {
                progress(session.progress)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await session.export()
        poll.cancel()
        guard session.status == .completed else { throw session.error ?? ExportError.failed }
        progress(1)
        return out
    }
}

// MARK: - Forma de onda

enum Waveform {
    private static func makeReader(for url: URL, range: CMTimeRange? = nil) async -> (AVAssetReader, AVAssetReaderTrackOutput, Double)? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let duration = try? await asset.load(.duration).seconds, duration > 0,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 8000
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        if let range { reader.timeRange = range }
        return (reader, output, duration)
    }

    private static func samples(from buffer: CMSampleBuffer) -> [Int16] {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return [] }
        let len = CMBlockBufferGetDataLength(block)
        var out = [Int16](repeating: 0, count: len / 2)
        out.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len / 2 * 2, destination: base)
            }
        }
        return out
    }

    /// Picos (0…1) em `bins` fatias do arquivo todo.
    static func peaks(url: URL, bins: Int = 400) async -> [Float] {
        guard let (reader, output, duration) = await makeReader(for: url) else { return [] }
        var peaks = [Float](repeating: 0, count: bins)
        let total = max(1, Int(duration * 8000))
        let per = max(1, total / bins)
        var index = 0
        reader.startReading()
        while let buf = output.copyNextSampleBuffer() {
            for s in samples(from: buf) {
                let bin = min(bins - 1, index / per)
                let v = Float(abs(Int(s))) / 32768
                if v > peaks[bin] { peaks[bin] = v }
                index += 1
            }
        }
        return peaks
    }

    /// Pico (0…1) de cada janela de `window` segundos dentro de um trecho.
    static func envelope(url: URL, start: Double, end: Double, window: Double) async -> [Float] {
        let range = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )
        guard let (reader, output, _) = await makeReader(for: url, range: range) else { return [] }
        let per = max(1, Int(8000 * window))
        var result: [Float] = []
        var cur: Float = 0
        var count = 0
        reader.startReading()
        while let buf = output.copyNextSampleBuffer() {
            for s in samples(from: buf) {
                let v = Float(abs(Int(s))) / 32768
                if v > cur { cur = v }
                count += 1
                if count == per {
                    result.append(cur)
                    cur = 0
                    count = 0
                }
            }
        }
        if count > 0 { result.append(cur) }
        return result
    }

    /// Maior pico (0…1) dentro de um trecho.
    static func peak(url: URL, start: Double, end: Double) async -> Float {
        let range = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )
        guard let (reader, output, _) = await makeReader(for: url, range: range) else { return 0 }
        var top: Float = 0
        reader.startReading()
        while let buf = output.copyNextSampleBuffer() {
            for s in samples(from: buf) {
                let v = Float(abs(Int(s))) / 32768
                if v > top { top = v }
            }
        }
        return top
    }
}

@MainActor @Observable
final class WaveformStore {
    static let shared = WaveformStore()
    var cache: [String: [Float]] = [:]

    func load(_ file: String) async {
        guard cache[file] == nil else { return }
        let url = Media.url(file)
        let result = await Task.detached(priority: .utility) { await Waveform.peaks(url: url) }.value
        cache[file] = result
    }
}

struct WaveformView: View {
    let peaks: [Float]
    var from: Double = 0
    var to: Double = 1
    var color: Color = .accentColor

    var body: some View {
        Canvas { ctx, size in
            let n = peaks.count
            guard n > 0 else { return }
            let a = min(n - 1, Int(from * Double(n)))
            let b = min(n, max(a + 1, Int((to * Double(n)).rounded(.up))))
            let count = b - a
            let barW = size.width / CGFloat(count)
            var path = Path()
            for i in 0..<count {
                let p = CGFloat(peaks[a + i])
                let h = max(1, p * size.height)
                path.addRect(CGRect(
                    x: CGFloat(i) * barW,
                    y: (size.height - h) / 2,
                    width: max(barW - 0.5, 0.5),
                    height: h
                ))
            }
            ctx.fill(path, with: .color(color))
        }
    }
}


// MARK: - Música que abaixa quando há voz (ducking)

struct SpeechSource {
    let file: String
    let from: Double
    let to: Double
    let at: Double      // posição na linha do tempo
}

@MainActor
enum Ducking {
    private static var cache: [String: [Float]] = [:]
    private static let window = 0.1

    /// Trechos da linha do tempo em que alguém está falando.
    static func speechWindows(_ sources: [SpeechSource]) async -> [(Double, Double)] {
        var spans: [(Double, Double)] = []
        for s in sources {
            let key = "\(s.file)|\(s.from)|\(s.to)"
            var env = cache[key]
            if env == nil {
                let url = Media.url(s.file)
                let from = s.from
                let to = s.to
                let computed = await Task.detached(priority: .utility) {
                    await Waveform.envelope(url: url, start: from, end: to, window: 0.1)
                }.value
                cache[key] = computed
                env = computed
            }
            guard let e = env, let top = e.max(), top > 0.02 else { continue }
            let threshold = max(0.02, top * 0.12)
            var begin: Double?
            for (i, v) in e.enumerated() {
                let time = s.at + Double(i) * window
                if v > threshold {
                    if begin == nil { begin = time }
                } else if let b = begin {
                    spans.append((b, time))
                    begin = nil
                }
            }
            if let b = begin { spans.append((b, s.at + Double(e.count) * window)) }
        }
        spans = spans.filter { $0.1 - $0.0 >= 0.25 }.sorted { $0.0 < $1.0 }
        var merged: [(Double, Double)] = []
        for sp in spans {
            if let last = merged.last, sp.0 - last.1 < 1.0 {
                merged[merged.count - 1] = (last.0, max(last.1, sp.1))
            } else {
                merged.append(sp)
            }
        }
        return merged
    }

    static func apply(
        _ p: AVMutableAudioMixInputParameters,
        base: Float, windows: [(Double, Double)],
        from: Double, to: Double, depth: Float = 0.25
    ) {
        func t(_ x: Double) -> CMTime { CMTime(seconds: x, preferredTimescale: 600) }
        p.setVolume(base, at: .zero)
        var last = 0.0
        for w in windows where w.1 > from && w.0 < to {
            let s = max(w.0, from)
            let e = min(w.1, to)
            guard e > s else { continue }
            let downStart = max(last, s - 0.25)
            if downStart < s {
                p.setVolumeRamp(fromStartVolume: base, toEndVolume: base * depth,
                                timeRange: CMTimeRange(start: t(downStart), end: t(s)))
            } else {
                p.setVolume(base * depth, at: t(s))
            }
            let upEnd = e + 0.5
            p.setVolumeRamp(fromStartVolume: base * depth, toEndVolume: base,
                            timeRange: CMTimeRange(start: t(e), end: t(upEnd)))
            last = upEnd
        }
    }
}

// MARK: - Faixas extras (música e voz), usadas no vídeo e no áudio

@MainActor
enum ExtraAudio {
    static func add(
        _ items: [AudioItem], to comp: AVMutableComposition,
        total: Double, speech: [(Double, Double)]
    ) async throws -> [AVMutableAudioMixInputParameters] {
        func t(_ x: Double) -> CMTime { CMTime(seconds: x, preferredTimescale: 600) }
        var out: [AVMutableAudioMixInputParameters] = []
        for item in items {
            var fileName = item.file
            if let level = item.cleanLevel, level > 0,
               let cleaned = try? await Cleaner.cleaned(file: item.file, level: level) {
                fileName = cleaned
            }
            let asset = AVURLAsset(url: Media.url(fileName))
            guard let src = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let room = total - item.offset
            guard room > 0.05 else { continue }
            let dur = min(item.sourceDuration, room)
            try? track.insertTimeRange(
                CMTimeRange(start: .zero, duration: t(dur)), of: src, at: t(item.offset)
            )
            let p = AVMutableAudioMixInputParameters(track: track)
            let base = Float(item.volume)
            if item.shouldDuck && !speech.isEmpty {
                Ducking.apply(p, base: base, windows: speech, from: item.offset, to: item.offset + dur)
            } else {
                p.setVolume(base, at: .zero)
            }
            out.append(p)
        }
        return out
    }
}

// MARK: - Limpeza de ruído (corta graves de vento/ar, chiado e ruído nas pausas)

@MainActor
enum Cleaner {
    private static var inflight: [String: Task<String, Error>] = [:]

    private static func stem(_ file: String) -> String {
        (file as NSString).deletingPathExtension
    }

    static func cleaned(file: String, level: Int) async throws -> String {
        let name = "clean-\(stem(file))-L\(level).m4a"
        if FileManager.default.fileExists(atPath: Media.url(name).path) { return name }
        if let running = inflight[name] { return try await running.value }

        var src = Media.url(file)
        var temp: URL?
        let ext = src.pathExtension.lowercased()
        if ["mov", "mp4", "m4v"].contains(ext) {
            // Vídeo: primeiro tira só o áudio.
            let extracted = try await extractAudio(from: src)
            src = extracted
            temp = extracted
        }
        let input = src
        let out = Media.url(name)
        let task: Task<String, Error> = Task.detached(priority: .userInitiated) {
            try CleanRender.render(src: input, out: out, level: level)
            return name
        }
        inflight[name] = task
        defer {
            inflight[name] = nil
            if let temp { try? FileManager.default.removeItem(at: temp) }
        }
        let result = try await task.value
        purge(file: file, keeping: name)
        return result
    }

    private static func extractAudio(from url: URL) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.loadTracks(withMediaType: .audio).first) != nil,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        else { throw ExportError.failed }
        let tmp = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        session.outputURL = tmp
        session.outputFileType = .m4a
        await session.export()
        guard session.status == .completed else { throw session.error ?? ExportError.failed }
        return tmp
    }

    static func purge(file: String, keeping: String? = nil) {
        let prefix = "clean-\(stem(file))-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Media.dir.path)) ?? []
        for n in names where n.hasPrefix(prefix) && n != keeping {
            try? FileManager.default.removeItem(at: Media.url(n))
        }
    }
}

enum CleanRender {
    static func render(src: URL, out: URL, level: Int) throws {
        let idx = min(2, max(0, level - 1))
        let highPass: [Float] = [80, 100, 130]
        let gateThreshold: [Float] = [-62, -52, -44]
        let gateRatio: [Float] = [2, 3, 5]

        let file = try AVAudioFile(forReading: src)
        let format = file.processingFormat

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 2)
        let hp = eq.bands[0]
        hp.filterType = .highPass
        hp.frequency = highPass[idx]
        hp.bypass = false
        let lp = eq.bands[1]
        lp.filterType = .lowPass
        lp.frequency = 14000
        lp.bypass = false

        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0
        )
        let dyn = AVAudioUnitEffect(audioComponentDescription: desc)

        engine.attach(player)
        engine.attach(eq)
        engine.attach(dyn)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: dyn, format: format)
        engine.connect(dyn, to: engine.mainMixerNode, format: format)

        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)

        // Porta de ruído (expansor): abaixa o que está muito baixo, como o chiado nas pausas.
        _ = AudioUnitSetParameter(dyn.audioUnit, kDynamicsProcessorParam_ExpansionThreshold, kAudioUnitScope_Global, 0, gateThreshold[idx], 0)
        _ = AudioUnitSetParameter(dyn.audioUnit, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, gateRatio[idx], 0)
        _ = AudioUnitSetParameter(dyn.audioUnit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, 20, 0)
        _ = AudioUnitSetParameter(dyn.audioUnit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 0, 0)

        try engine.start()
        player.scheduleFile(file, at: nil)
        player.play()

        let tmp = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderBitRateKey: 128_000
        ]
        let outFile = try AVAudioFile(forWriting: tmp, settings: settings)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: engine.manualRenderingMaximumFrameCount
        ) else { throw ExportError.failed }

        var stalls = 0
        while engine.manualRenderingSampleTime < file.length {
            let remaining = file.length - engine.manualRenderingSampleTime
            let frames = AVAudioFrameCount(min(Int64(buffer.frameCapacity), remaining))
            let status = try engine.renderOffline(frames, to: buffer)
            switch status {
            case .success:
                try outFile.write(from: buffer)
                stalls = 0
            case .insufficientDataFromInputNode, .cannotDoInCurrentContext:
                stalls += 1
                if stalls > 3000 { throw ExportError.failed }
                usleep(1000)
            case .error:
                throw ExportError.failed
            @unknown default:
                throw ExportError.failed
            }
        }
        engine.stop()

        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: tmp, to: out)
    }
}

/// Escolha da força da limpeza de ruído.
struct CleanPicker: View {
    let level: Int
    let onChange: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Limpeza de ruído", selection: Binding(get: { level }, set: { onChange($0) })) {
                Text("Desligada").tag(0)
                Text("Leve").tag(1)
                Text("Média").tag(2)
                Text("Forte").tag(3)
            }
            .pickerStyle(.segmented)
            if level > 0 {
                Text("Corta graves e chiado. Na primeira vez o app prepara uma cópia limpa, o que pode demorar alguns segundos.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
