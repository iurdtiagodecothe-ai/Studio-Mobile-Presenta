import AVFoundation
import Speech

// MARK: - Modelos de vídeo

struct VideoTemplate: Identifiable {
    let id: String
    let name: String
    let icon: String
    let transition: TransitionKind
    let look: Look
    let captionStyle: CaptionStyle
    let captionAnim: CaptionAnim
    let captionSize: Int
    let captionPosition: Int

    static let all: [VideoTemplate] = [
        .init(id: "impacto", name: "Impacto", icon: "bolt.fill", transition: .zoom, look: .vivid,
              captionStyle: .outline, captionAnim: .pop, captionSize: 2, captionPosition: 1),
        .init(id: "cinema", name: "Cinema", icon: "film", transition: .fadeBlack, look: .cinema,
              captionStyle: .shadow, captionAnim: .fade, captionSize: 1, captionPosition: 2),
        .init(id: "limpo", name: "Limpo", icon: "sparkles", transition: .fade, look: .none,
              captionStyle: .box, captionAnim: .fade, captionSize: 1, captionPosition: 2),
        .init(id: "dinamico", name: "Dinâmico", icon: "figure.run", transition: .slide, look: .vivid,
              captionStyle: .highlight, captionAnim: .pop, captionSize: 2, captionPosition: 2),
        .init(id: "nostalgia", name: "Nostalgia", icon: "clock.arrow.circlepath", transition: .fade, look: .vintage,
              captionStyle: .shadow, captionAnim: .fade, captionSize: 1, captionPosition: 2),
        .init(id: "serio", name: "Sério", icon: "text.alignleft", transition: .none, look: .cool,
              captionStyle: .strip, captionAnim: .none, captionSize: 1, captionPosition: 2)
    ]

    /// Aplica o modelo a todos os clipes (o texto das legendas não muda).
    func apply(to project: inout Project) {
        for i in project.clips.indices {
            project.clips[i].captionStyle = captionStyle
            project.clips[i].captionAnim = captionAnim
            project.clips[i].captionSize = captionSize
            project.clips[i].captionPosition = captionPosition
            var g = project.clips[i].grade ?? Grade()
            g.look = look
            project.clips[i].grade = g
            project.clips[i].transitionIn = i == 0 ? nil : transition
        }
    }
}

// MARK: - Edição automática

enum AutoEditError: LocalizedError {
    case denied, unavailable, nothing
    var errorDescription: String? {
        switch self {
        case .denied: return "Permita o reconhecimento de fala em Ajustes → Apresenta Estúdio."
        case .unavailable: return "O reconhecimento de fala não está disponível para este idioma agora."
        case .nothing: return "Nenhuma fala encontrada neste clipe."
        }
    }
}

enum AutoEdit {
    struct Phrase {
        var start: Double
        var end: Double
        var text: String
    }

    // MARK: Cortar silêncios

    /// Trechos com voz (em tempo do arquivo original). Nil se não houver o que cortar.
    static func voicedRanges(of clip: Clip) async -> [ClosedRange<Double>]? {
        let window = 0.05
        let env = await Waveform.envelope(
            url: Media.url(clip.file), start: clip.trimStart, end: clip.trimEnd, window: window
        )
        guard env.count > 10 else { return nil }
        let sorted = env.sorted()
        let floor = sorted[Int(Double(sorted.count) * 0.2)]
        let top = sorted[Int(Double(sorted.count) * 0.95)]
        guard top > 0.02 else { return nil }
        let threshold = max(0.015, floor + (top - floor) * 0.15)

        var segments: [(Int, Int)] = []
        var begin: Int?
        for (i, v) in env.enumerated() {
            if v > threshold {
                if begin == nil { begin = i }
            } else if let b = begin {
                segments.append((b, i))
                begin = nil
            }
        }
        if let b = begin { segments.append((b, env.count)) }
        guard !segments.isEmpty else { return nil }

        let minGap = Int(0.45 / window)
        var merged: [(Int, Int)] = []
        for s in segments {
            if let last = merged.last, s.0 - last.1 < minGap {
                merged[merged.count - 1].1 = s.1
            } else {
                merged.append(s)
            }
        }
        let pad = 0.12
        var ranges: [ClosedRange<Double>] = []
        for s in merged {
            let a = max(clip.trimStart, clip.trimStart + Double(s.0) * window - pad)
            let b = min(clip.trimEnd, clip.trimStart + Double(s.1) * window + pad)
            if b - a >= 0.3 { ranges.append(a...b) }
        }
        guard !ranges.isEmpty else { return nil }
        let kept = ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        // Só vale a pena se tirar pelo menos meio segundo.
        guard clip.length - kept >= 0.5 else { return nil }
        return ranges
    }

    // MARK: Legendas automáticas

    private final class TaskBox {
        var task: SFSpeechRecognitionTask?
        var done = false
    }

    static func transcribe(_ clip: Clip, localeID: String) async throws -> [Phrase] {
        let status = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard status == .authorized else { throw AutoEditError.denied }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID)), recognizer.isAvailable else {
            throw AutoEditError.unavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: Media.url(clip.file))
        request.shouldReportPartialResults = false
        let box = TaskBox()
        let segments: [SFTranscriptionSegment] = try await withCheckedThrowingContinuation { cont in
            box.task = recognizer.recognitionTask(with: request) { result, error in
                if box.done { return }
                if let error {
                    box.done = true
                    cont.resume(throwing: error)
                } else if let result, result.isFinal {
                    box.done = true
                    cont.resume(returning: result.bestTranscription.segments)
                }
            }
        }
        box.task = nil
        let inside = segments.filter { $0.timestamp + $0.duration > clip.trimStart && $0.timestamp < clip.trimEnd }
        let phrases = group(inside)
        guard !phrases.isEmpty else { throw AutoEditError.nothing }
        return phrases
    }

    private static func group(_ segments: [SFTranscriptionSegment]) -> [Phrase] {
        var result: [Phrase] = []
        var words: [String] = []
        var start = 0.0
        var lastEnd = 0.0
        func flush() {
            guard !words.isEmpty else { return }
            var text = words.joined(separator: " ")
            text = text.prefix(1).uppercased() + text.dropFirst()
            result.append(Phrase(start: start, end: lastEnd, text: text))
            words = []
        }
        for s in segments {
            let gap = s.timestamp - lastEnd
            let length = words.joined(separator: " ").count
            if !words.isEmpty && (gap > 0.7 || words.count >= 7 || length > 38) { flush() }
            if words.isEmpty { start = s.timestamp }
            words.append(s.substring)
            lastEnd = s.timestamp + s.duration
        }
        flush()
        return result
    }

    /// Cria um clipe por frase, sem deixar buracos entre eles.
    static func clips(from phrases: [Phrase], base clip: Clip) -> [Clip] {
        var out: [Clip] = []
        for (i, p) in phrases.enumerated() {
            var c = clip
            c.id = UUID()
            c.trimStart = i == 0 ? clip.trimStart : max(clip.trimStart, p.start - 0.1)
            if i == phrases.count - 1 {
                c.trimEnd = clip.trimEnd
            } else {
                c.trimEnd = max(c.trimStart + 0.3, min(clip.trimEnd, phrases[i + 1].start - 0.1))
            }
            c.caption = p.text
            c.transitionIn = i == 0 ? clip.transitionIn : nil
            out.append(c)
        }
        return out
    }

    /// Cria um clipe por trecho com voz.
    static func clips(from ranges: [ClosedRange<Double>], base clip: Clip) -> [Clip] {
        var out: [Clip] = []
        for (i, r) in ranges.enumerated() {
            var c = clip
            c.id = UUID()
            c.trimStart = r.lowerBound
            c.trimEnd = r.upperBound
            c.caption = i == 0 ? clip.caption : ""
            c.transitionIn = i == 0 ? clip.transitionIn : nil
            out.append(c)
        }
        return out
    }
}
