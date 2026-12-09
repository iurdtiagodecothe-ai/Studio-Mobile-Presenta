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

// MARK: - Tela da câmera

struct CameraView: View {
    var onFinished: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var camera = CameraController()
    @State private var showGrid = false
    @State private var focusPoint: CGPoint?
    @State private var zoomAtPinchStart: CGFloat?
    @State private var presetStore = CameraPresetStore()
    @State private var showSavePreset = false
    @State private var presetName = ""

    static var isAvailable: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                ZStack {
                    CameraPreview(session: camera.session, controller: camera) { devicePoint, layerPoint in
                        camera.focus(at: devicePoint)
                        focusPoint = layerPoint
                        Task {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            focusPoint = nil
                        }
                    }
                    if showGrid { gridOverlay }
                    if let p = focusPoint {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(.yellow, lineWidth: 2)
                            .frame(width: 70, height: 70)
                            .position(p)
                            .allowsHitTesting(false)
                    }
                    if let note = camera.note {
                        VStack {
                            Text(note)
                                .font(.caption)
                                .multilineTextAlignment(.center)
                                .padding(8)
                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                                .padding(10)
                            Spacer()
                        }
                        .allowsHitTesting(false)
                    }
                    if camera.denied {
                        Text("Permita a câmera em Ajustes → Apresenta Estúdio.")
                            .multilineTextAlignment(.center)
                            .padding()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            if zoomAtPinchStart == nil { zoomAtPinchStart = camera.zoom }
                            camera.setZoom((zoomAtPinchStart ?? 1) * value.magnification)
                        }
                        .onEnded { _ in zoomAtPinchStart = nil }
                )
                bottomControls
            }
            .padding(.horizontal, 8)
        }
        .preferredColorScheme(.dark)
        .alert("Salvar predefinição", isPresented: $showSavePreset) {
            TextField("Nome", text: $presetName)
            Button("Salvar") {
                let clean = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                presetStore.add(camera.snapshot(named: clean.isEmpty ? "Minha câmera" : clean))
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Guarda lente, zoom, exposição, qualidade, taxa de quadros e modo.")
        }
        .task {
            camera.onFinished = { url in
                onFinished(url)
                dismiss()
            }
            await camera.start()
        }
        .onDisappear { camera.stop() }
    }

    // MARK: Peças

    private var topBar: some View {
        HStack(spacing: 14) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.title3)
            }
            .disabled(camera.isRecording)
            Spacer()
            if camera.isRecording {
                Text(timeText(camera.elapsed))
                    .font(.headline.monospacedDigit())
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.red, in: Capsule())
            }
            Spacer()
            Button {
                camera.setQuality4K(!camera.is4K)
            } label: {
                Text(camera.is4K ? "4K" : "HD").font(.subheadline.bold())
            }
            .disabled(camera.isRecording)
            if camera.torchAvailable {
                Button {
                    camera.setTorch(!camera.torchOn)
                } label: {
                    Image(systemName: camera.torchOn ? "bolt.fill" : "bolt.slash").font(.title3)
                }
            }
            Menu {
                Picker("Taxa de quadros", selection: Binding(
                    get: { camera.fps },
                    set: { camera.setFrameRate($0) }
                )) {
                    Text("24 fps").tag(24)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                Button("Efeitos do sistema (Retrato, Luz de estúdio)", systemImage: "person.crop.circle.badge.moon") {
                    camera.showSystemEffects()
                }
            } label: {
                Image(systemName: "slider.horizontal.3").font(.title3)
            }
            Menu {
                ForEach(presetStore.presets) { p in
                    Button(p.name, systemImage: "bookmark") { camera.apply(p) }
                }
                if !presetStore.presets.isEmpty {
                    Menu("Excluir") {
                        ForEach(presetStore.presets) { p in
                            Button(p.name, role: .destructive) { presetStore.remove(p.id) }
                        }
                    }
                }
                Button("Salvar ajustes atuais…", systemImage: "plus") {
                    presetName = ""
                    showSavePreset = true
                }
            } label: {
                Image(systemName: "bookmark").font(.title3)
            }
            Button {
                showGrid.toggle()
            } label: {
                Image(systemName: showGrid ? "grid" : "square").font(.title3)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private var bottomControls: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CameraMode.allCases) { m in
                        Button {
                            camera.setMode(m)
                        } label: {
                            Label(m.title, systemImage: m.icon)
                                .font(.footnote.bold())
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(
                                    m == camera.mode ? Color.accentColor : Color.white.opacity(0.12),
                                    in: Capsule()
                                )
                                .foregroundStyle(.white)
                        }
                    }
                }
            }
            HStack(spacing: 10) {
                Image(systemName: "sun.max").foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(camera.exposureBias) },
                        set: { camera.setExposure(Float($0)) }
                    ),
                    in: -2...2
                )
                Text(String(format: "%+.1f", camera.exposureBias))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 40)
            }
            HStack(spacing: 10) {
                Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(camera.zoom) },
                        set: { camera.setZoom(CGFloat($0)) }
                    ),
                    in: 1...Double(max(camera.maxZoom, 1.01))
                )
                Text(String(format: "%.1f×", Double(camera.zoom)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 40)
            }
            HStack {
                HStack(spacing: 8) {
                    ForEach(camera.lenses) { lens in
                        Button(lens.label) { camera.use(lens.device) }
                            .font(.footnote.bold())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(
                                lens.id == camera.currentLensID ? Color.yellow.opacity(0.9) : Color.white.opacity(0.12),
                                in: Capsule()
                            )
                            .foregroundStyle(lens.id == camera.currentLensID ? .black : .white)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    camera.toggleRecording()
                } label: {
                    ZStack {
                        Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                        RoundedRectangle(cornerRadius: camera.isRecording ? 8 : 30)
                            .fill(.red)
                            .frame(width: camera.isRecording ? 30 : 60, height: camera.isRecording ? 30 : 60)
                    }
                }

                Button {
                    camera.flip()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title2)
                }
                .disabled(camera.isRecording)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .foregroundStyle(.white)
        }
        .padding(.vertical, 10)
    }

    private var gridOverlay: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3
                    let y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }

    private func timeText(_ s: Double) -> String {
        let t = Int(s)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}
