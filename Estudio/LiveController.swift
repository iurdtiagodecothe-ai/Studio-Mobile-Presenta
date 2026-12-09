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
    var bitRate: Int { self == .p720 ? 3_000_000 : 4_000_000 }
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
    @ObservationIgnored private var outputs: [Output] = []
    var warning: String?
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

    struct Target { let name: String; let server: String; let key: String }
    private struct Output { let name: String; let connection: RTMPConnection; let stream: RTMPStream }

    func start(_ targets: [Target]) async {
        guard !isBusy else { return }
        guard !targets.isEmpty else {
            state = .failed("Escolha pelo menos um destino e preencha a chave de transmissão.")
            return
        }
        state = .connecting
        elapsed = 0
        warning = nil
        await applyOrientation()

        var problems: [String] = []
        for t in targets {
            let server = t.server.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = t.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !server.isEmpty, !key.isEmpty else { problems.append(t.name); continue }
            let conn = RTMPConnection()
            let rtmpStream = RTMPStream(connection: conn)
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
                _ = try await conn.connect(server)
                _ = try await rtmpStream.publish(key)
                outputs.append(Output(name: t.name, connection: conn, stream: rtmpStream))
            } catch {
                problems.append(t.name)
                _ = try? await rtmpStream.close()
                await mixer.removeOutput(rtmpStream)
                try? await conn.close()
            }
        }
        if outputs.isEmpty {
            state = .failed("Não foi possível transmitir. Confira o servidor e a chave, e se a live está criada na plataforma.")
            return
        }
        if !problems.isEmpty {
            warning = "Não conectou em: \(problems.joined(separator: ", ")). Os outros seguem no ar."
        }
        state = .live
        startTicker()
    }

    func stop() async {
        ticker?.cancel()
        ticker = nil
        let current = outputs
        outputs = []
        for o in current { await close(o) }
        if state == .live || state == .connecting { state = .idle }
        fps = 0
        warning = nil
    }

    private func close(_ o: Output) async {
        _ = try? await o.stream.close()
        await mixer.removeOutput(o.stream)
        try? await o.connection.close()
    }

    private func startTicker() {
        let began = Date()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(began)
                if let first = self.outputs.first {
                    self.fps = Int(await first.stream.currentFPS)
                }
                var alive: [Output] = []
                var lost: [String] = []
                for o in self.outputs {
                    if await o.connection.connected { alive.append(o) } else { lost.append(o.name); await self.close(o) }
                }
                self.outputs = alive
                if alive.isEmpty {
                    self.ticker = nil
                    self.state = .failed("A conexão com a plataforma caiu. Toque em Transmitir para tentar de novo.")
                    self.fps = 0
                    return
                }
                if !lost.isEmpty {
                    self.warning = "A conexão com \(lost.joined(separator: ", ")) caiu. Os outros seguem no ar."
                }
            }
        }
    }
}
