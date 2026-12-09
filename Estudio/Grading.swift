import AVFoundation
import CoreImage
import SwiftUI
import UIKit

// MARK: - Looks (cor)

enum Look: String, Codable, CaseIterable, Identifiable {
    case none, vivid, warm, cool, cinema, bw, vintage, soft, drama
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Original"
        case .vivid: return "Vívido"
        case .warm: return "Quente"
        case .cool: return "Frio"
        case .cinema: return "Cinema"
        case .bw: return "P&B"
        case .vintage: return "Vintage"
        case .soft: return "Suave"
        case .drama: return "Dramático"
        }
    }
}

extension CIImage {
    func filtered(_ name: String, _ params: [String: Any] = [:]) -> CIImage {
        var p = params
        p[kCIInputImageKey] = self
        return CIFilter(name: name, parameters: p)?.outputImage ?? self
    }
}

struct Grade: Codable, Hashable {
    var look: Look = .none
    var brightness: Double = 0      // -0,3 … 0,3
    var contrast: Double = 1        // 0,5 … 1,5
    var saturation: Double = 1      // 0 … 2
    var warmth: Double = 0          // -1 … 1

    var isNeutral: Bool {
        look == .none && brightness == 0 && contrast == 1 && saturation == 1 && warmth == 0
    }

    /// Texto curto e seguro para nome de arquivo.
    var key: String {
        let nums = String(format: "%.2f_%.2f_%.2f_%.2f", brightness, contrast, saturation, warmth)
        return (look.rawValue + "_" + nums)
            .replacingOccurrences(of: ".", with: "p")
            .replacingOccurrences(of: "-", with: "n")
    }

    static let context = CIContext()

    private func controls(_ img: CIImage, sat: Double = 1, con: Double = 1, bri: Double = 0) -> CIImage {
        img.filtered("CIColorControls", [
            kCIInputSaturationKey: sat,
            kCIInputContrastKey: con,
            kCIInputBrightnessKey: bri
        ])
    }

    private func temperature(_ img: CIImage, neutral: Double) -> CIImage {
        img.filtered("CITemperatureAndTint", [
            "inputNeutral": CIVector(x: neutral, y: 0),
            "inputTargetNeutral": CIVector(x: 6500, y: 0)
        ])
    }

    private func vignette(_ img: CIImage, intensity: Double, radius: Double) -> CIImage {
        img.filtered("CIVignette", [
            kCIInputIntensityKey: intensity,
            kCIInputRadiusKey: radius
        ])
    }

    func apply(to input: CIImage) -> CIImage {
        var img = input
        switch look {
        case .none:
            break
        case .vivid:
            img = controls(img, sat: 1.35, con: 1.1)
        case .warm:
            img = controls(temperature(img, neutral: 7800), sat: 1.05)
        case .cool:
            img = temperature(img, neutral: 5200)
        case .cinema:
            img = vignette(controls(temperature(img, neutral: 6900), sat: 0.85, con: 1.15), intensity: 0.5, radius: 2)
        case .bw:
            img = img.filtered("CIPhotoEffectMono")
        case .vintage:
            let sepia = img.filtered("CISepiaTone", [kCIInputIntensityKey: 0.6])
            img = vignette(controls(sepia, con: 0.95), intensity: 0.8, radius: 1.5)
        case .soft:
            img = controls(img, sat: 0.8, con: 0.85, bri: 0.05)
        case .drama:
            img = vignette(controls(img, sat: 0.9, con: 1.35), intensity: 0.9, radius: 1.5)
        }
        if brightness != 0 || contrast != 1 || saturation != 1 {
            img = controls(img, sat: saturation, con: contrast, bri: brightness)
        }
        if warmth != 0 {
            img = temperature(img, neutral: 6500 + warmth * 1500)
        }
        return img.cropped(to: input.extent)
    }

    func thumbnail(from posterFile: String) -> UIImage? {
        guard let ui = UIImage(contentsOfFile: Media.url(posterFile).path),
              let ci = CIImage(image: ui) else { return nil }
        let out = apply(to: ci)
        guard let cg = Grade.context.createCGImage(out, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Aplicar o look ao vídeo (com cache)

@MainActor
enum Grading {
    private static var inflight: [String: Task<String, Error>] = [:]

    private static func stem(_ file: String) -> String {
        (file as NSString).deletingPathExtension
    }

    /// Devolve o nome do arquivo com o look aplicado (cria só se ainda não existir).
    static func graded(file: String, grade: Grade) async throws -> String {
        let name = "graded-\(stem(file))-\(grade.key).mov"
        if FileManager.default.fileExists(atPath: Media.url(name).path) { return name }
        if let running = inflight[name] { return try await running.value }

        let task = Task<String, Error> { try await render(file: file, grade: grade, name: name) }
        inflight[name] = task
        defer { inflight[name] = nil }
        let result = try await task.value
        purge(file: file, keeping: name)
        return result
    }

    private static func render(file: String, grade: Grade, name: String) async throws -> String {
        let asset = AVURLAsset(url: Media.url(file))
        let composition = AVMutableVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            let out = grade.apply(to: request.sourceImage)
            request.finish(with: out, context: nil)
        })
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw ExportError.failed
        }
        let tmp = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
        session.outputURL = tmp
        session.outputFileType = .mov
        session.videoComposition = composition
        await session.export()
        guard session.status == .completed else { throw session.error ?? ExportError.failed }
        try? FileManager.default.removeItem(at: Media.url(name))
        try FileManager.default.moveItem(at: tmp, to: Media.url(name))
        return name
    }

    /// Apaga as versões com look de um arquivo (menos a indicada).
    static func purge(file: String, keeping: String? = nil) {
        let prefix = "graded-\(stem(file))-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Media.dir.path)) ?? []
        for n in names where n.hasPrefix(prefix) && n != keeping {
            try? FileManager.default.removeItem(at: Media.url(n))
        }
    }
}

// MARK: - Peças de interface

struct LookThumb: View {
    let posterFile: String?
    let look: Look
    let selected: Bool
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Color.white.opacity(0.06)
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .frame(width: 64, height: 86)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? Color.accentColor : .clear, lineWidth: 3)
            )
            Text(look.title).font(.caption2)
        }
        .task(id: posterFile) {
            guard let posterFile else { return }
            let l = look
            image = await Task.detached(priority: .utility) {
                Grade(look: l).thumbnail(from: posterFile)
            }.value
        }
    }
}

/// Sliders de ajuste fino. Só aplicam ao soltar (cada mudança regrava o clipe).
struct GradeEditor: View {
    let onCommit: (Double, Double, Double, Double) -> Void
    @State private var b: Double
    @State private var c: Double
    @State private var s: Double
    @State private var w: Double

    init(grade: Grade, onCommit: @escaping (Double, Double, Double, Double) -> Void) {
        self.onCommit = onCommit
        _b = State(initialValue: grade.brightness)
        _c = State(initialValue: grade.contrast)
        _s = State(initialValue: grade.saturation)
        _w = State(initialValue: grade.warmth)
    }

    var body: some View {
        VStack(spacing: 8) {
            row("Brilho", $b, -0.3...0.3)
            row("Contraste", $c, 0.5...1.5)
            row("Saturação", $s, 0...2)
            row("Temperatura", $w, -1...1)
            Button("Zerar ajustes") {
                b = 0; c = 1; s = 1; w = 0
                onCommit(b, c, s, w)
            }
            .buttonStyle(.bordered)
        }
        .padding(.top, 6)
    }

    private func row(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).font(.footnote).frame(width: 90, alignment: .leading)
            Slider(value: value, in: range) { editing in
                if !editing { onCommit(b, c, s, w) }
            }
        }
    }
}
