import AVFoundation
import HaishinKit
import Observation
import RTMPHaishinKit
import SwiftUI
import VideoToolbox

enum LiveState: Equatable {
    case idle, connecting, live
    case failed(String)
}

enum LiveQuality: String, CaseIterable, Identifiable {
    case p720, p1080
    var id: String { rawValue }
    var title: String { self == .p720 ? "720p" : "1080p" }
    var bitRate: Int { self == .p720 ? 3_000_000 : 5_000_000 }
    func size(vertical: Bool) -> CGSize {
        let landscape = self == .p720 ? CGSize(width: 1280, height: 720) : CGSize(width: 1920, height: 1080)
        return vertical ? CGSize(width: landscape.height, height: landscape.width) : landscape
    }
}

/// Câmera + microfone + envio por RTMP.
@MainActor @Observable
final class LiveController: MTHKViewRepresentable.PreviewSource {
    var state: LiveState = .idle
    var elapsed: Double = 0
    var fps: Int = 0
    var position: AVCaptureDevice.Position = .back
    var torchOn = false
    var muted = false
    var quality: LiveQuality = .p720
    var vertical: Bool = UIDevice.current.userInterfaceIdiom == .phone

    @ObservationIgnored let mixer = MediaMixer()
    @ObservationIgnored private var connection: RTMPConnection?
    @ObservationIgnored private var stream: RTMPStream?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var prepared = false

    var isBusy: Bool { state == .connecting || state == .live }

    nonisolated func connect(to view: MTHKView) {
        Task { await mixer.addOutput(view) }
    }

    // MARK: Pré-visualização

    func prepare() async {
        guard !prepared else { return }
        prepared = true
        let cam = await AVCaptureDevice.requestAccess(for: .video)
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard cam else {
            state = .failed("Permita a câmera em Ajustes → Apresenta Estúdio.")
            prepared = false
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)

        if mic {
            try? await mixer.attachAudio(AVCaptureDevice.default(for: .audio))
        }
        await attachCamera()
        await applyOrientation()
        await mixer.startRunning()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func shutdown() async {
        await stop()
        await mixer.stopRunning()
        try? await mixer.attachAudio(nil)
        try? await mixer.attachVideo(nil)
        UIApplication.shared.isIdleTimerDisabled = false
        prepared = false
    }

    private func attachCamera() async {
        let pos = position
        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos)
        let mirrored = pos == .front
        try? await mixer.attachVideo(device) { unit in
            unit.isVideoMirrored = mirrored
            unit.preferredVideoStabilizationMode = .auto
        }
    }

    func applyOrientation() async {
        if vertical {
            await mixer.setVideoOrientation(.portrait)
            return
        }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let interface = scene?.interfaceOrientation ?? .landscapeRight
        let orientation = DeviceUtil.videoOrientation(by: interface)
        await mixer.setVideoOrientation(interface.isLandscape ? (orientation ?? .landscapeRight) : .landscapeRight)
    }

    // MARK: Controles

    func flipCamera() async {
        position = (position == .back) ? .front : .back
        torchOn = false
        await attachCamera()
        await applyOrientation()
    }

    func setTorch(_ on: Bool) async {
        torchOn = on
        await mixer.setTorchEnabled(on)
    }

    func setMuted(_ value: Bool) async {
        muted = value
        var settings = await mixer.audioMixerSettings
        settings.isMuted = value
        await mixer.setAudioMixerSettings(settings)
    }

    func setOrientation(vertical value: Bool) async {
        guard !isBusy else { return }
        vertical = value
        await applyOrientation()
    }

    // MARK: Transmissão

    func start(server: String, key: String) async {
        guard !isBusy else { return }
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty, !cleanKey.isEmpty else {
            state = .failed("Preencha o servidor e a chave de transmissão.")
            return
        }
        state = .connecting
        elapsed = 0
        await applyOrientation()

        let conn = RTMPConnection()
        let rtmpStream = RTMPStream(connection: conn)
        connection = conn
        stream = rtmpStream
        await mixer.addOutput(rtmpStream)

        do {
            try await rtmpStream.setVideoSettings(VideoCodecSettings(
                videoSize: quality.size(vertical: vertical),
                bitRate: quality.bitRate,
                profileLevel: kVTProfileLevel_H264_High_AutoLevel as String,
                scalingMode: .trim,
                bitRateMode: .average,
                maxKeyFrameIntervalDuration: 2
            ))
            try await rtmpStream.setAudioSettings(AudioCodecSettings(bitRate: 128_000))
            _ = try await conn.connect(cleanServer)
            _ = try await rtmpStream.publish(cleanKey)
            state = .live
            startTicker()
        } catch {
            await stop()
            state = .failed("Não foi possível transmitir. Confira o servidor e a chave, e se a live está criada na plataforma. (\(error))")
        }
    }

    func stop() async {
        ticker?.cancel()
        ticker = nil
        if let stream {
            _ = try? await stream.close()
            await mixer.removeOutput(stream)
        }
        if let connection {
            try? await connection.close()
        }
        stream = nil
        connection = nil
        if state == .live || state == .connecting { state = .idle }
        fps = 0
    }

    private func startTicker() {
        let began = Date()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(began)
                if let stream = self.stream {
                    self.fps = Int(await stream.currentFPS)
                }
                if let conn = self.connection, await conn.connected == false {
                    await self.stop()
                    self.state = .failed("A conexão com a plataforma caiu. Toque em Transmitir para tentar de novo.")
                    return
                }
            }
        }
    }
}
