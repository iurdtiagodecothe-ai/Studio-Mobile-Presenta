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

enum SceneLayout: String, CaseIterable, Identifiable {
    case single, pip, sideBySide
    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: return "Câmera única"
        case .pip: return "Você no canto"
        case .sideBySide: return "Lado a lado"
        }
    }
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

    var layout: SceneLayout = .single
    var recording = false
    var recElapsed: Double = 0
    let dualSupported = AVCaptureMultiCamSession.isMultiCamSupported

    @ObservationIgnored let mixer = MediaMixer(
        captureSessionMode: AVCaptureMultiCamSession.isMultiCamSupported ? .multi : .single
    )
    @ObservationIgnored private let recorder = StreamRecorder()
    @ObservationIgnored private var recTicker: Task<Void, Never>?
    @ObservationIgnored @ScreenActor private var sceneObjects: [ScreenObject] = []
    var swapped = false
    var lowerThird = ""
    var saveCopy = UserDefaults.standard.bool(forKey: "live.saveCopy") {
        didSet { UserDefaults.standard.set(saveCopy, forKey: "live.saveCopy") }
    }
    @ObservationIgnored private var autoRecorded = false
    @ObservationIgnored private var outputs: [Output] = []
    var warning: String?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var prepared = false

    var isBusy: Bool { state == .connecting || state == .live || recording }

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
        _ = await stopRecording()
        if layout != .single { await setLayout(.single) }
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
        await applyOrientationOnly()
        await applyScene()
    }

    private func applyOrientationOnly() async {
        if vertical {
            await mixer.setVideoOrientation(.portrait)
            return
        }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let interface = scene?.interfaceOrientation ?? .landscapeRight
        let orientation = DeviceUtil.videoOrientation(by: interface)
        await mixer.setVideoOrientation(interface.isLandscape ? (orientation ?? .landscapeRight) : .landscapeRight)
    }

    // MARK: Cenas (duas câmeras e título)

    func setLayout(_ new: SceneLayout) async {
        guard new != layout, !isBusy else { return }
        if new != .single {
            guard dualSupported else { return }
            if layout == .single {
                let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                try? await mixer.attachVideo(back, track: 0) { unit in unit.preferredVideoStabilizationMode = .auto }
                try? await mixer.attachVideo(front, track: 1) { unit in unit.isVideoMirrored = true }
            }
            layout = new
            torchOn = false
        } else {
            layout = .single
            swapped = false
            try? await mixer.attachVideo(nil, track: 1)
            position = .back
            await attachCamera()
        }
        await applyOrientationOnly()
        await applyScene()
    }

    func setLowerThird(_ text: String) async {
        lowerThird = text
        await applyScene()
    }

    func swapCameras() async {
        guard layout == .pip else { return }
        swapped.toggle()
        await applyScene()
    }

    /// Redesenha tudo o que fica por cima da câmera (cena e título).
    func applyScene() async {
        let size = quality.size(vertical: vertical)
        let title = lowerThird.trimmingCharacters(in: .whitespacesAndNewlines)
        let layoutNow = layout
        let swappedNow = swapped
        let verticalNow = vertical
        let needScreen = layoutNow != .single || !title.isEmpty

        var vs = await mixer.videoMixerSettings
        vs.mode = needScreen ? .offscreen : .passthrough
        vs.mainTrack = (layoutNow == .pip && swappedNow) ? 1 : 0
        await mixer.setVideoMixerSettings(vs)

        let mixerRef = mixer
        await Task { @ScreenActor in
            for o in self.sceneObjects { await mixerRef.screen.removeChild(o) }
            self.sceneObjects = []
            guard needScreen else { return }
            await mixerRef.screen.size = size
            await mixerRef.screen.backgroundColor = UIColor.black.cgColor
            var objects: [ScreenObject] = []

            @ScreenActor func video(_ track: UInt8, _ s: CGSize) -> VideoTrackScreenObject {
                let o = VideoTrackScreenObject()
                o.track = track
                o.videoGravity = .resizeAspectFill
                o.size = s
                return o
            }

            switch layoutNow {
            case .pip:
                let o = video(swappedNow ? 0 : 1, CGSize(width: size.width * 0.28, height: size.height * 0.28))
                o.cornerRadius = 16
                o.horizontalAlignment = .right
                o.verticalAlignment = .bottom
                o.layoutMargin = .init(top: 0, left: 0, bottom: 24, right: 24)
                objects.append(o)
            case .sideBySide:
                if verticalNow {
                    let half = CGSize(width: size.width, height: size.height / 2)
                    let top = video(0, half)
                    top.horizontalAlignment = .center
                    top.verticalAlignment = .top
                    let bottom = video(1, half)
                    bottom.horizontalAlignment = .center
                    bottom.verticalAlignment = .bottom
                    objects += [top, bottom]
                } else {
                    let half = CGSize(width: size.width / 2, height: size.height)
                    let left = video(0, half)
                    left.horizontalAlignment = .left
                    left.verticalAlignment = .middle
                    let right = video(1, half)
                    right.horizontalAlignment = .right
                    right.verticalAlignment = .middle
                    objects += [left, right]
                }
            case .single:
                break
            }

            if !title.isEmpty {
                let t = TextScreenObject()
                t.string = title
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                t.attributes = [
                    .font: UIFont.boldSystemFont(ofSize: size.height > size.width ? 54 : 44),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: para,
                    .strokeColor: UIColor.black,
                    .strokeWidth: -4
                ]
                t.size = CGSize(width: size.width * 0.9, height: 300)
                t.horizontalAlignment = .center
                t.verticalAlignment = .bottom
                t.layoutMargin = .init(top: 0, left: 0, bottom: size.height * 0.08, right: 0)
                objects.append(t)
            }
            for o in objects { try? await mixerRef.screen.addChild(o) }
            self.sceneObjects = objects
        }.value
    }

    // MARK: Gravar a cena em arquivo

    func startRecording() async {
        guard !recording, state != .connecting else { return }
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        do {
            try await recorder.startRecording(url)
            await mixer.addOutput(recorder)
            recording = true
            recElapsed = 0
            let began = Date()
            recTicker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    self?.recElapsed = Date().timeIntervalSince(began)
                }
            }
        } catch {
            warning = "Não foi possível gravar a cena."
        }
    }

    func stopRecording() async -> URL? {
        guard recording else { return nil }
        recording = false
        recTicker?.cancel()
        recTicker = nil
        let url = try? await recorder.stopRecording()
        await mixer.removeOutput(recorder)
        return url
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
        if saveCopy && !recording {
            await startRecording()
            autoRecorded = recording
        }
    }

    func stop() async {
        ticker?.cancel()
        ticker = nil
        let current = outputs
        outputs = []
        warning = nil
        for o in current { await close(o) }
        if autoRecorded {
            autoRecorded = false
            if let url = await stopRecording() {
                let saved = await Compositor.saveToPhotos(url)
                try? FileManager.default.removeItem(at: url)
                warning = saved ? "Cópia da transmissão salva na galeria." : "Não foi possível salvar a cópia na galeria."
            }
        }
        if state == .live || state == .connecting { state = .idle }
        fps = 0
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
