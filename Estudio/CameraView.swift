import AVFoundation
import Observation
import SwiftUI
import UIKit

// MARK: - Controlador da câmera

struct Lens: Identifiable {
    let device: AVCaptureDevice
    let label: String
    var id: String { device.uniqueID }
}

enum CameraMode: String, Codable, CaseIterable, Identifiable {
    case normal, spotlight, night, cinema, autoFrame
    var id: String { rawValue }
    var title: String {
        switch self {
        case .normal: return "Normal"
        case .spotlight: return "Realce de luz"
        case .night: return "Noite"
        case .cinema: return "Cinema 24"
        case .autoFrame: return "Auto-enquadrar"
        }
    }
    var icon: String {
        switch self {
        case .normal: return "camera"
        case .spotlight: return "light.max"
        case .night: return "moon.stars"
        case .cinema: return "film"
        case .autoFrame: return "person.crop.rectangle"
        }
    }
}

struct CameraPreset: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var front: Bool
    var lensLabel: String
    var zoom: Double
    var exposure: Double
    var is4K: Bool
    var fps: Int
    var mode: CameraMode
    var torch: Bool
}

@MainActor @Observable
final class CameraPresetStore {
    var presets: [CameraPreset] = []
    @ObservationIgnored private let key = "camera.presets"

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let p = try? JSONDecoder().decode([CameraPreset].self, from: d) {
            presets = p
        }
    }

    func add(_ p: CameraPreset) {
        presets.append(p)
        save()
    }

    func remove(_ id: UUID) {
        presets.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(d, forKey: key)
        }
    }
}

@MainActor @Observable
final class CameraController: NSObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()

    var position: AVCaptureDevice.Position = .back
    var lenses: [Lens] = []
    var currentLensID: String?
    var zoom: CGFloat = 1
    var maxZoom: CGFloat = 1
    var exposureBias: Float = 0
    var torchOn = false
    var torchAvailable = false
    var is4K = false
    var isRecording = false
    var elapsed: Double = 0
    var denied = false
    var mode: CameraMode = .normal
    var fps = 30
    var note: String?
    var micLevel: Float = 0
    var micMuted = false

    @ObservationIgnored var onFinished: ((URL) -> Void)?
    @ObservationIgnored private let output = AVCaptureMovieFileOutput()
    @ObservationIgnored private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private let queue = DispatchQueue(label: "estudio.camera")
    @ObservationIgnored weak var previewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored private var rotation: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var rotationObserver: NSKeyValueObservation?
    @ObservationIgnored private var rotationDeviceID: String?

    // MARK: Início / fim

    func start() async {
        let video = await AVCaptureDevice.requestAccess(for: .video)
        let audio = await AVCaptureDevice.requestAccess(for: .audio)
        guard video else {
            denied = true
            return
        }
        if !configured {
            configured = true
            session.beginConfiguration()
            session.sessionPreset = .hd1920x1080
            if audio,
               let mic = AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic),
               session.canAddInput(micInput) {
                session.addInput(micInput)
            }
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            refreshLenses()
            if let first = lenses.first(where: { $0.label == "1×" }) ?? lenses.first {
                use(first.device)
            }
        }
        let s = session
        queue.async { s.startRunning() }
    }

    func stop() {
        ticker?.cancel()
        if output.isRecording { output.stopRecording() }
        setTorch(false)
        let s = session
        queue.async { s.stopRunning() }
    }

    // MARK: Lentes

    private func refreshLenses() {
        if position == .front {
            if let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
                lenses = [Lens(device: d, label: "Frontal")]
            }
            return
        }
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera
        ]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        var list: [Lens] = []
        for d in found {
            switch d.deviceType {
            case .builtInUltraWideCamera: list.append(Lens(device: d, label: "0,5×"))
            case .builtInWideAngleCamera: list.append(Lens(device: d, label: "1×"))
            case .builtInTelephotoCamera: list.append(Lens(device: d, label: "Tele"))
            default: break
            }
        }
        let order = ["0,5×", "1×", "Tele"]
        lenses = list.sorted { (order.firstIndex(of: $0.label) ?? 9) < (order.firstIndex(of: $1.label) ?? 9) }
    }

    func use(_ newDevice: AVCaptureDevice) {
        guard let input = try? AVCaptureDeviceInput(device: newDevice) else { return }
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            videoInput = input
            device = newDevice
        }
        session.commitConfiguration()

        currentLensID = newDevice.uniqueID
        zoom = 1
        maxZoom = min(newDevice.maxAvailableVideoZoomFactor, 10)
        exposureBias = 0
        torchOn = false
        torchAvailable = newDevice.hasTorch
        configure { $0.videoZoomFactor = 1 }
        configure { $0.setExposureTargetBias(0, completionHandler: nil) }
        setMode(mode)
        refreshRotation()
    }

    /// Faz a imagem acompanhar a posição do aparelho (iPad deitado = imagem na horizontal).
    func refreshRotation() {
        guard let d = device, let layer = previewLayer else { return }
        if rotationDeviceID != d.uniqueID || rotation == nil {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: layer)
            rotation = coordinator
            rotationDeviceID = d.uniqueID
            rotationObserver = coordinator.observe(
                \.videoRotationAngleForHorizonLevelPreview,
                options: [.initial, .new]
            ) { [weak self] coord, _ in
                let angle = coord.videoRotationAngleForHorizonLevelPreview
                Task { @MainActor in self?.applyPreviewAngle(angle) }
            }
        }
        if let angle = rotation?.videoRotationAngleForHorizonLevelPreview {
            applyPreviewAngle(angle)
        }
    }

    private func applyPreviewAngle(_ angle: CGFloat) {
        if let c = previewLayer?.connection, c.isVideoRotationAngleSupported(angle) {
            c.videoRotationAngle = angle
        }
    }

    func flip() {
        position = (position == .back) ? .front : .back
        refreshLenses()
        if let d = lenses.first(where: { $0.label == "1×" })?.device ?? lenses.first?.device {
            use(d)
        }
    }

    // MARK: Ajustes

    private func configure(_ change: (AVCaptureDevice) -> Void) {
        guard let d = device else { return }
        do {
            try d.lockForConfiguration()
            change(d)
            d.unlockForConfiguration()
        } catch {
            print("Câmera: \(error)")
        }
    }

    func setZoom(_ value: CGFloat) {
        guard let d = device else { return }
        let v = min(max(value, d.minAvailableVideoZoomFactor), maxZoom)
        zoom = v
        configure { $0.videoZoomFactor = v }
    }

    func setExposure(_ value: Float) {
        guard let d = device else { return }
        let v = min(max(value, d.minExposureTargetBias), d.maxExposureTargetBias)
        exposureBias = v
        configure { $0.setExposureTargetBias(v, completionHandler: nil) }
    }

    func focus(at point: CGPoint) {
        configure { d in
            if d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) {
                d.focusPointOfInterest = point
                d.focusMode = .autoFocus
            }
            if d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.autoExpose) {
                d.exposurePointOfInterest = point
                d.exposureMode = .autoExpose
            }
        }
    }

    func setTorch(_ on: Bool) {
        torchOn = on
        configure { d in
            if d.hasTorch { d.torchMode = on ? .on : .off }
        }
    }

    func setQuality4K(_ on: Bool) {
        let preset: AVCaptureSession.Preset = on ? .hd4K3840x2160 : .hd1920x1080
        session.beginConfiguration()
        if session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            is4K = on
        } else {
            is4K = false
        }
        session.commitConfiguration()
        setFrameRate(fps)
    }

    // MARK: Modos e predefinições

    func showNote(_ text: String) {
        note = text
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if note == text { note = nil }
        }
    }

    func setFrameRate(_ value: Int) {
        guard let d = device else { return }
        let f = Double(value)
        let ok = d.activeFormat.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= f && f <= $0.maxFrameRate }
        guard ok else {
            showNote("\(value) fps não é compatível com esta lente ou qualidade.")
            return
        }
        fps = value
        let dur = CMTime(value: 1, timescale: CMTimeScale(value))
        configure {
            $0.activeVideoMinFrameDuration = dur
            $0.activeVideoMaxFrameDuration = dur
        }
    }

    func setMode(_ m: CameraMode) {
        mode = m
        configure { d in
            if d.isLowLightBoostSupported {
                d.automaticallyEnablesLowLightBoostWhenAvailable = (m == .night)
            }
        }
        setCenterStage(m == .autoFrame)
        switch m {
        case .normal, .autoFrame:
            setExposure(0); setFrameRate(30)
        case .spotlight:
            setExposure(0.7); setFrameRate(30)
        case .night:
            setExposure(1.0); setFrameRate(30)
        case .cinema:
            setExposure(0); setFrameRate(24)
        }
    }

    private func setCenterStage(_ on: Bool) {
        guard let d = device, d.activeFormat.isCenterStageSupported else {
            if on { showNote("Auto-enquadrar não é compatível com esta câmera.") }
            return
        }
        AVCaptureDevice.centerStageControlMode = .cooperative
        AVCaptureDevice.isCenterStageEnabled = on
    }

    /// Abre o painel do iOS com Retrato, Luz de estúdio etc.
    func showSystemEffects() {
        AVCaptureDevice.showSystemUserInterface(.videoEffects)
    }

    func snapshot(named name: String) -> CameraPreset {
        CameraPreset(
            name: name,
            front: position == .front,
            lensLabel: lenses.first(where: { $0.id == currentLensID })?.label ?? "1×",
            zoom: Double(zoom),
            exposure: Double(exposureBias),
            is4K: is4K,
            fps: fps,
            mode: mode,
            torch: torchOn
        )
    }

    func apply(_ p: CameraPreset) {
        let wanted: AVCaptureDevice.Position = p.front ? .front : .back
        if position != wanted { flip() }
        if let lens = lenses.first(where: { $0.label == p.lensLabel }), lens.id != currentLensID {
            use(lens.device)
        }
        if p.is4K != is4K { setQuality4K(p.is4K) }
        setMode(p.mode)
        setFrameRate(p.fps)
        setZoom(CGFloat(p.zoom))
        setExposure(Float(p.exposure))
        if torchAvailable { setTorch(p.torch) }
    }

    // MARK: Microfone

    func updateMeter() {
        guard !micMuted, let channels = output.connection(with: .audio)?.audioChannels, !channels.isEmpty else {
            if micLevel != 0 { micLevel = 0 }
            return
        }
        let db = channels.map { $0.averagePowerLevel }.max() ?? -160
        micLevel = max(0, min(1, (db + 60) / 60))
    }

    func setMicMuted(_ muted: Bool) {
        micMuted = muted
        output.connection(with: .audio)?.isEnabled = !muted
    }

    // MARK: Gravação

    func toggleRecording() {
        if output.isRecording {
            output.stopRecording()
            return
        }
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
        if let c = output.connection(with: .video) {
            let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
            if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .auto }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = (position == .front)
            }
        }
        output.startRecording(to: url, recordingDelegate: self)
        isRecording = true
        elapsed = 0
        let began = Date()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                self?.elapsed = Date().timeIntervalSince(began)
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        Task { @MainActor in
            self.ticker?.cancel()
            self.isRecording = false
            if FileManager.default.fileExists(atPath: outputFileURL.path) {
                self.onFinished?(outputFileURL)
            }
        }
    }
}

// MARK: - Pré-visualização

final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let controller: CameraController
    var onTap: (_ devicePoint: CGPoint, _ layerPoint: CGPoint) -> Void

    func makeUIView(context: Context) -> CameraPreviewView {
        let v = CameraPreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        v.addGestureRecognizer(tap)
        context.coordinator.view = v
        controller.previewLayer = v.previewLayer
        return v
    }

    func updateUIView(_ v: CameraPreviewView, context: Context) {
        context.coordinator.parent = self
        controller.previewLayer = v.previewLayer
        controller.refreshRotation()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject {
        var parent: CameraPreview
        weak var view: CameraPreviewView?
        init(_ parent: CameraPreview) { self.parent = parent }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            let p = g.location(in: v)
            parent.onTap(v.previewLayer.captureDevicePointConverted(fromLayerPoint: p), p)
        }
    }
}
