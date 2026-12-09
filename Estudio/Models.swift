import Foundation

// MARK: - Modelos

enum TransitionKind: String, Codable, CaseIterable, Identifiable {
    case none, fade, fadeBlack, slide, slideUp, zoom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Corte seco"
        case .fade: return "Dissolver"
        case .fadeBlack: return "Fade pelo preto"
        case .slide: return "Deslizar"
        case .slideUp: return "Subir"
        case .zoom: return "Zoom"
        }
    }
}

enum CaptionStyle: String, Codable, CaseIterable, Identifiable {
    case box, outline, shadow, strip, highlight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .box: return "Caixa"
        case .outline: return "Contorno"
        case .shadow: return "Sombra"
        case .strip: return "Faixa"
        case .highlight: return "Destaque"
        }
    }
}

enum CaptionAnim: String, Codable, CaseIterable, Identifiable {
    case none, fade, pop
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Sem animação"
        case .fade: return "Surgir"
        case .pop: return "Pulo"
        }
    }
}

struct TimelineItem {
    let start: Double
    let length: Double
    let overlapIn: Double
    let clip: Clip
    var end: Double { start + length }
}

struct Clip: Identifiable, Codable, Hashable {
    var id = UUID()
    var file: String
    var posterFile: String?
    var isPhoto: Bool = false
    var sourceDuration: Double
    var trimStart: Double = 0
    var trimEnd: Double
    var caption: String = ""
    var captionPosition: Int = 2   // 0 topo, 1 centro, 2 baixo
    var muted: Bool = false
    var cleanLevel: Int?               // limpeza de ruído do som do clipe
    var captionStyle: CaptionStyle?
    var captionSize: Int?              // 0 pequena, 1 média, 2 grande
    var captionAnim: CaptionAnim?
    var grade: Grade?                   // look e ajustes de cor
    var transitionIn: TransitionKind?   // transição ao entrar (ignorada no 1º clipe)

    var length: Double { max(0.1, trimEnd - trimStart) }
    var transition: TransitionKind { transitionIn ?? .none }
    var style: CaptionStyle { captionStyle ?? .box }
    var sizeIndex: Int { min(2, max(0, captionSize ?? 1)) }
    var anim: CaptionAnim { captionAnim ?? .none }
}

enum AudioKind: String, Codable {
    case music, voice
}

struct AudioItem: Identifiable, Codable, Hashable {
    var id = UUID()
    var file: String
    var name: String
    var kind: AudioKind
    var sourceDuration: Double
    var volume: Double = 1
    var offset: Double = 0
    var cleanLevel: Int?          // 0 desligada, 1 leve, 2 média, 3 forte
    var duck: Bool?               // abaixar quando houver voz

    var shouldDuck: Bool { duck ?? (kind == .music) }
}

enum ProjectKind: String, Codable {
    case video, audio
}

struct AudioClip: Identifiable, Codable, Hashable {
    var id = UUID()
    var file: String
    var name: String
    var sourceDuration: Double
    var trimStart: Double = 0
    var trimEnd: Double
    var volume: Double = 1
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var cleanLevel: Int?

    var length: Double { max(0.05, trimEnd - trimStart) }
}

struct Project: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var updated = Date()
    var clips: [Clip] = []
    var audios: [AudioItem] = []
    var kind: ProjectKind?
    var audioClips: [AudioClip]?

    var isAudio: Bool { kind == .audio }
    var tracks: [AudioClip] { audioClips ?? [] }

    var totalDuration: Double {
        isAudio ? tracks.reduce(0) { $0 + $1.length } : (timeline().last?.end ?? 0)
    }

    /// Posição de cada clipe na linha do tempo, já considerando a sobreposição das transições.
    func timeline() -> [TimelineItem] {
        var items: [TimelineItem] = []
        var cursor = 0.0
        var prev: Clip?
        for c in clips {
            var ov = 0.0
            if let p = prev, c.transition != .none {
                ov = min(0.5, p.length / 2, c.length / 2)
            }
            let start = max(0, cursor - ov)
            items.append(TimelineItem(start: start, length: c.length, overlapIn: ov, clip: c))
            cursor = start + c.length
            prev = c
        }
        return items
    }
}

// MARK: - Arquivos do app

enum Media {
    static var dir: URL {
        let url = URL.documentsDirectory.appending(path: "Media")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func url(_ name: String) -> URL {
        dir.appending(path: name)
    }

    static func copyIn(_ url: URL, defaultExt: String = "mov") -> String? {
        let ext = url.pathExtension.isEmpty ? defaultExt : url.pathExtension
        let name = UUID().uuidString + "." + ext
        do {
            try FileManager.default.copyItem(at: url, to: Media.url(name))
            return name
        } catch {
            print("Erro ao copiar arquivo: \(error)")
            return nil
        }
    }

    static func remove(_ name: String?) {
        guard let name else { return }
        try? FileManager.default.removeItem(at: url(name))
    }
}
