import AVFoundation
import CoreVideo
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Vídeo escolhido na galeria (copiado para dentro do app).
struct PickedMovie: Transferable {
    let fileName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(Media.url(movie.fileName))
        } importing: { received in
            guard let name = Media.copyIn(received.file) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return PickedMovie(fileName: name)
        }
    }
}

enum MediaImport {
    static let renderSize = CGSize(width: 1080, height: 1920)
    static let stillSeconds: Double = 10

    /// Cria o Clip a partir de um arquivo de vídeo já dentro do app.
    static func clip(forVideo file: String) async -> Clip? {
        let asset = AVURLAsset(url: Media.url(file))
        guard let d = try? await asset.load(.duration).seconds, d.isFinite, d > 0 else { return nil }
        let poster = await poster(forVideo: file)
        return Clip(file: file, posterFile: poster, isPhoto: false, sourceDuration: d, trimStart: 0, trimEnd: d)
    }

    /// Transforma uma foto num pequeno vídeo (para entrar na linha do tempo como qualquer clipe).
    static func clip(forPhotoData data: Data) async -> Clip? {
        guard let image = UIImage(data: data) else { return nil }
        let big = image.downscaled(maxDimension: 2160)
        guard let file = try? await stillMovie(from: big) else { return nil }
        var posterName: String?
        if let jpg = big.downscaled(maxDimension: 540).jpegData(compressionQuality: 0.8) {
            let n = UUID().uuidString + ".jpg"
            if (try? jpg.write(to: Media.url(n))) != nil { posterName = n }
        }
        return Clip(file: file, posterFile: posterName, isPhoto: true,
                    sourceDuration: stillSeconds, trimStart: 0, trimEnd: 3)
    }

    static func poster(forVideo file: String) async -> String? {
        let asset = AVURLAsset(url: Media.url(file))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 540, height: 540)
        guard let result = try? await generator.image(at: .zero),
              let jpg = UIImage(cgImage: result.image).jpegData(compressionQuality: 0.8) else { return nil }
        let name = UUID().uuidString + ".jpg"
        do {
            try jpg.write(to: Media.url(name))
            return name
        } catch {
            return nil
        }
    }

    static func audioItem(from url: URL, kind: AudioKind, name: String) async -> AudioItem? {
        guard let file = Media.copyIn(url, defaultExt: "m4a") else { return nil }
        let asset = AVURLAsset(url: Media.url(file))
        let d = (try? await asset.load(.duration).seconds) ?? 0
        guard d.isFinite, d > 0 else {
            Media.remove(file)
            return nil
        }
        return AudioItem(file: file, name: name, kind: kind, sourceDuration: d)
    }

    // MARK: Foto -> vídeo

    private static func stillMovie(from image: UIImage) async throws -> String {
        let size = renderSize
        let name = UUID().uuidString + ".mp4"
        let url = Media.url(name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height)
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height)
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        guard let buffer = pixelBuffer(from: image, size: size) else { throw CocoaError(.fileWriteUnknown) }

        for second in 0...Int(stillSeconds) {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let t = CMTime(seconds: Double(second), preferredTimescale: 600)
            adaptor.append(buffer, withPresentationTime: t)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: stillSeconds, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return name
    }

    private static func pixelBuffer(from image: UIImage, size: CGSize) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, Int(size.width), Int(size.height),
            kCVPixelFormatType_32BGRA, nil, &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))

        // Preenche a tela (corta o excesso), centralizado.
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let w = image.size.width * scale
        let h = image.size.height * scale
        let rect = CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)

        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        image.draw(in: rect)
        UIGraphicsPopContext()
        return buffer
    }
}

extension UIImage {
    func downscaled(maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        let factor = min(1, maxDimension / max(longest, 1))
        let target = CGSize(
            width: (size.width * factor).rounded(),
            height: (size.height * factor).rounded()
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            self.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
