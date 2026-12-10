import AVFoundation
import Photos
import UIKit

struct BuiltVideo {
    let composition: AVMutableComposition
    let video: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix?
    let duration: Double
}

enum ExportError: LocalizedError {
    case empty, failed
    var errorDescription: String? {
        switch self {
        case .empty: return "Adicione pelo menos um item."
        case .failed: return "Não foi possível exportar o vídeo."
        }
    }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case vertical, square, horizontal
    var id: String { rawValue }
    var title: String {
        switch self {
        case .vertical: return "Vertical 9:16"
        case .square: return "Quadrado 1:1"
        case .horizontal: return "Horizontal 16:9"
        }
    }
    var size: CGSize {
        switch self {
        case .vertical: return CGSize(width: 1080, height: 1920)
        case .square: return CGSize(width: 1080, height: 1080)
        case .horizontal: return CGSize(width: 1920, height: 1080)
        }
    }
}

enum ExportQuality: String, CaseIterable, Identifiable {
    case high, small
    var id: String { rawValue }
    var title: String { self == .high ? "Alta" : "Arquivo menor" }
    var preset: String { self == .high ? AVAssetExportPresetHighestQuality : AVAssetExportPresetMediumQuality }
}

@MainActor
enum Compositor {
    static var size = MediaImport.renderSize

    private static func t(_ x: Double) -> CMTime {
        CMTime(seconds: x, preferredTimescale: 600)
    }

    /// Monta a linha do tempo (vídeo + áudio). Com `forExport` também desenha as legendas.
    /// Os clipes alternam entre duas faixas, para poder se sobrepor nas transições.
    static func build(_ project: Project, forExport: Bool, format: ExportFormat = .vertical) async throws -> BuiltVideo {
        size = format.size
        let items = project.timeline()
        guard !items.isEmpty else { throw ExportError.empty }

        let comp = AVMutableComposition()
        var vTracks: [AVMutableCompositionTrack] = []
        var aTracks: [AVMutableCompositionTrack] = []
        for _ in 0..<2 {
            guard let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let a = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw ExportError.failed }
            vTracks.append(v)
            aTracks.append(a)
        }
        let clipAudioParams = [
            AVMutableAudioMixInputParameters(track: aTracks[0]),
            AVMutableAudioMixInputParameters(track: aTracks[1])
        ]
        var fills: [CGAffineTransform] = []
        var speechSources: [SpeechSource] = []

        for (i, item) in items.enumerated() {
            let k = i % 2
            var fileName = item.clip.file
            if let g = item.clip.grade, !g.isNeutral,
               let graded = try? await Grading.graded(file: item.clip.file, grade: g) {
                fileName = graded
            }
            let asset = AVURLAsset(url: Media.url(fileName))
            guard let src = try await asset.loadTracks(withMediaType: .video).first else { throw ExportError.failed }
            let range = CMTimeRange(
                start: t(item.clip.trimStart),
                duration: t(item.end) - t(item.start)
            )
            try vTracks[k].insertTimeRange(range, of: src, at: t(item.start))

            var audioAsset = asset
            if let level = item.clip.cleanLevel, level > 0, !item.clip.muted,
               let cleaned = try? await Cleaner.cleaned(file: item.clip.file, level: level) {
                audioAsset = AVURLAsset(url: Media.url(cleaned))
            }
            if !item.clip.muted, let a = try await audioAsset.loadTracks(withMediaType: .audio).first {
                try? aTracks[k].insertTimeRange(range, of: a, at: t(item.start))
                speechSources.append(SpeechSource(
                    file: item.clip.file, from: item.clip.trimStart, to: item.clip.trimEnd, at: item.start
                ))
                let nextOverlap = i + 1 < items.count ? items[i + 1].overlapIn : 0
                if item.overlapIn > 0 {
                    clipAudioParams[k].setVolumeRamp(
                        fromStartVolume: 0, toEndVolume: 1,
                        timeRange: CMTimeRange(start: t(item.start), end: t(item.start + item.overlapIn))
                    )
                } else {
                    clipAudioParams[k].setVolume(1, at: t(item.start))
                }
                if nextOverlap > 0 {
                    clipAudioParams[k].setVolumeRamp(
                        fromStartVolume: 1, toEndVolume: 0,
                        timeRange: CMTimeRange(start: t(item.end - nextOverlap), end: t(item.end))
                    )
                }
            }

            let natural = try await src.load(.naturalSize)
            let pref = try await src.load(.preferredTransform)
            fills.append(fillTransform(natural: natural, preferred: pref))
        }

        // Instruções de vídeo: trechos "solo" e trechos de transição, sem lacunas.
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var lastEnd = CMTime.zero

        func append(_ end: Double, _ layers: [AVMutableVideoCompositionLayerInstruction]) {
            let endTime = t(end)
            guard endTime > lastEnd else { return }
            let ins = AVMutableVideoCompositionInstruction()
            ins.timeRange = CMTimeRange(start: lastEnd, end: endTime)
            ins.layerInstructions = layers
            instructions.append(ins)
            lastEnd = endTime
        }

        for (i, item) in items.enumerated() {
            let nextOverlap = i + 1 < items.count ? items[i + 1].overlapIn : 0
            let soloEnd = item.end - nextOverlap
            if soloEnd > item.start + item.overlapIn {
                let l = AVMutableVideoCompositionLayerInstruction(assetTrack: vTracks[i % 2])
                l.setTransform(fills[i], at: lastEnd)
                append(soloEnd, [l])
            }
            if nextOverlap > 0 {
                let next = items[i + 1]
                let range = CMTimeRange(start: lastEnd, end: t(item.end))
                let layers = transitionLayers(
                    kind: next.clip.transition,
                    outTrack: vTracks[i % 2], inTrack: vTracks[(i + 1) % 2],
                    outFill: fills[i], inFill: fills[i + 1],
                    range: range
                )
                append(item.end, layers)
            }
        }
        guard !instructions.isEmpty else { throw ExportError.empty }
        let total = items.last?.end ?? 0

        // Áudios extras (música e voz), com a música abaixando quando há voz
        var speech: [(Double, Double)] = []
        if project.audios.contains(where: { $0.shouldDuck }) {
            var sources = speechSources
            for item in project.audios where item.kind == .voice {
                sources.append(SpeechSource(file: item.file, from: 0, to: item.sourceDuration, at: item.offset))
            }
            speech = await Ducking.speechWindows(sources)
        }
        let extras = try await ExtraAudio.add(project.audios, to: comp, total: total, speech: speech)
        let mix = AVMutableAudioMix()
        mix.inputParameters = clipAudioParams + extras

        let vc = AVMutableVideoComposition()
        vc.renderSize = size
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        vc.instructions = instructions

        if forExport {
            let parent = CALayer()
            parent.frame = CGRect(origin: .zero, size: size)
            let videoLayer = CALayer()
            videoLayer.frame = parent.frame
            parent.addSublayer(videoLayer)
            for item in items where !item.clip.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parent.addSublayer(captionLayer(item.clip, start: item.start, length: item.length))
            }
            vc.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer, in: parent
            )
        }
        return BuiltVideo(composition: comp, video: vc, audioMix: mix, duration: total)
    }

    // MARK: Transições

    private static func transitionLayers(
        kind: TransitionKind,
        outTrack: AVMutableCompositionTrack, inTrack: AVMutableCompositionTrack,
        outFill: CGAffineTransform, inFill: CGAffineTransform,
        range: CMTimeRange
    ) -> [AVMutableVideoCompositionLayerInstruction] {
        let outL = AVMutableVideoCompositionLayerInstruction(assetTrack: outTrack)
        let inL = AVMutableVideoCompositionLayerInstruction(assetTrack: inTrack)
        let w = size.width
        let h = size.height
        let half = CMTimeRange(start: range.start, duration: CMTimeMultiplyByRatio(range.duration, multiplier: 1, divisor: 2))
        let secondHalf = CMTimeRange(start: half.end, end: range.end)

        switch kind {
        case .none, .fade:
            outL.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: range)
            inL.setOpacity(1, at: range.start)
            inL.setTransform(inFill, at: range.start)
            outL.setTransform(outFill, at: range.start)
            return [outL, inL]

        case .fadeBlack:
            outL.setTransform(outFill, at: range.start)
            outL.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: half)
            inL.setTransform(inFill, at: range.start)
            inL.setOpacity(0, at: range.start)
            inL.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1, timeRange: secondHalf)
            return [inL, outL]

        case .slide:
            outL.setTransformRamp(
                fromStart: outFill,
                toEnd: outFill.concatenating(CGAffineTransform(translationX: -w, y: 0)),
                timeRange: range
            )
            inL.setTransformRamp(
                fromStart: inFill.concatenating(CGAffineTransform(translationX: w, y: 0)),
                toEnd: inFill,
                timeRange: range
            )
            return [outL, inL]

        case .slideUp:
            outL.setTransformRamp(
                fromStart: outFill,
                toEnd: outFill.concatenating(CGAffineTransform(translationX: 0, y: -h)),
                timeRange: range
            )
            inL.setTransformRamp(
                fromStart: inFill.concatenating(CGAffineTransform(translationX: 0, y: h)),
                toEnd: inFill,
                timeRange: range
            )
            return [outL, inL]

        case .zoom:
            let s: CGFloat = 1.35
            let zoomed = outFill
                .concatenating(CGAffineTransform(translationX: -w / 2, y: -h / 2))
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: w / 2, y: h / 2))
            outL.setTransformRamp(fromStart: outFill, toEnd: zoomed, timeRange: range)
            outL.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: range)
            inL.setTransform(inFill, at: range.start)
            return [outL, inL]
        }
    }

    // MARK: Enquadramento 9:16 (preenche a tela)

    private static func fillTransform(natural: CGSize, preferred: CGAffineTransform) -> CGAffineTransform {
        let rect = CGRect(origin: .zero, size: natural).applying(preferred)
        let w = max(abs(rect.width), 1)
        let h = max(abs(rect.height), 1)
        let scale = max(size.width / w, size.height / h)
        let dx = (size.width - w * scale) / 2
        let dy = (size.height - h * scale) / 2
        return preferred
            .concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
    }

    // MARK: Legenda

    private static func captionLayer(_ clip: Clip, start: Double, length: Double) -> CALayer {
        let style = clip.style
        let fontSize: CGFloat = [48, 64, 84][clip.sizeIndex]
        let text = style == .outline ? clip.caption.uppercased() : clip.caption
        let margin: CGFloat = style == .strip ? 0 : 80
        let width = size.width - margin * 2
        let padH: CGFloat = 24
        let padV: CGFloat = style == .strip ? 36 : 20
        let font = UIFont(name: "Helvetica-Bold", size: fontSize) ?? UIFont.boldSystemFont(ofSize: fontSize)
        let para = NSMutableParagraphStyle()
        para.alignment = .center

        let textColor: UIColor
        switch style {
        case .outline: textColor = UIColor(red: 1, green: 0.9, blue: 0.2, alpha: 1)
        case .highlight: textColor = .black
        default: textColor = .white
        }
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: para, .foregroundColor: textColor
        ]
        if style == .outline {
            attrs[.strokeColor] = UIColor.black
            attrs[.strokeWidth] = -6
        }
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let textRect = attributed.boundingRect(
            with: CGSize(width: width - padH * 2, height: 1000),
            options: [.usesLineFragmentOrigin],
            context: nil
        )
        let textH = ceil(textRect.height)
        let boxH = textH + padV * 2

        // No export, a origem da camada é embaixo à esquerda.
        let y: CGFloat
        switch clip.captionPosition {
        case 0: y = size.height - boxH - 220
        case 1: y = (size.height - boxH) / 2
        default: y = 260
        }

        let box = CALayer()
        box.frame = CGRect(x: margin, y: y, width: width, height: boxH)
        switch style {
        case .box:
            box.backgroundColor = UIColor.black.withAlphaComponent(0.4).cgColor
            box.cornerRadius = 28
        case .strip:
            box.backgroundColor = UIColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 0.95).cgColor
        case .highlight:
            box.backgroundColor = UIColor(red: 1, green: 0.85, blue: 0.1, alpha: 1).cgColor
            box.cornerRadius = 20
        case .outline, .shadow:
            break
        }
        box.opacity = 0

        let layer = CATextLayer()
        layer.frame = CGRect(x: padH, y: padV, width: width - padH * 2, height: textH)
        layer.string = attributed
        layer.isWrapped = true
        layer.alignmentMode = .center
        layer.contentsScale = 1
        if style == .outline || style == .shadow {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.9
            layer.shadowRadius = 8
            layer.shadowOffset = CGSize(width: 0, height: -4)
        }
        box.addSublayer(layer)

        let begin = AVCoreAnimationBeginTimeAtZero + start
        let anim: CAAnimation
        if clip.anim == .none {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 1
            anim = a
        } else {
            let edge = min(0.3, length / 3) / max(length, 0.01)
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = [0, 1, 1, 0]
            a.keyTimes = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
            anim = a
        }
        anim.beginTime = begin
        anim.duration = length
        anim.isRemovedOnCompletion = false
        anim.fillMode = .removed
        box.add(anim, forKey: "show")

        if clip.anim == .pop {
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.7
            pop.toValue = 1
            pop.beginTime = begin
            pop.duration = 0.25
            pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pop.isRemovedOnCompletion = false
            pop.fillMode = .removed
            box.add(pop, forKey: "pop")
        }
        return box
    }

    // MARK: Exportar

    static func export(
        _ project: Project,
        format: ExportFormat = .vertical,
        quality: ExportQuality = .high,
        progress: @escaping @MainActor (Float) -> Void
    ) async throws -> URL {
        let built = try await build(project, forExport: true, format: format)
        let safe = project.name.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }
        let out = URL.temporaryDirectory.appending(path: (safe.isEmpty ? "Video" : safe) + ".mp4")
        try? FileManager.default.removeItem(at: out)

        guard let session = AVAssetExportSession(asset: built.composition, presetName: quality.preset) else {
            throw ExportError.failed
        }
        session.outputURL = out
        session.outputFileType = .mp4
        session.videoComposition = built.video
        session.audioMix = built.audioMix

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

    static func saveToPhotos(_ url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            return true
        } catch {
            return false
        }
    }
}
