import AVFoundation
import HaishinKit
import SwiftUI

// MARK: - Ajustes das transmissões

@MainActor @Observable
final class LiveSettings {
    var enabled: Set<LiveDestination> = [.youtube]
    var servers: [LiveDestination: String] = [:]
    var keys: [LiveDestination: String] = [:]
    var showKey = false

    init() { load() }

    func load() {
        let ud = UserDefaults.standard
        var on: Set<LiveDestination> = []
        for d in LiveDestination.enabled {
            servers[d] = ud.string(forKey: d.serverKey) ?? d.defaultServer
            keys[d] = SecretStore.get(d.secretKey)
            let isOn = ud.object(forKey: d.onKey) == nil ? (d == .youtube) : ud.bool(forKey: d.onKey)
            if isOn { on.insert(d) }
        }
        enabled = on
    }

    func save() {
        let ud = UserDefaults.standard
        for d in LiveDestination.enabled {
            ud.set(servers[d] ?? d.defaultServer, forKey: d.serverKey)
            ud.set(enabled.contains(d), forKey: d.onKey)
            SecretStore.set(keys[d] ?? "", for: d.secretKey)
        }
    }

    var chosen: [LiveDestination] { LiveDestination.enabled.filter { enabled.contains($0) } }

    var canStart: Bool {
        !chosen.isEmpty && chosen.allSatisfy { !(keys[$0] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var targets: [LiveController.Target] {
        chosen.map { LiveController.Target(name: $0.title, server: servers[$0] ?? $0.defaultServer, key: keys[$0] ?? "") }
    }
}

// MARK: - Medidor do microfone

struct MicMeter: View {
    let camera: CameraController

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12))
                Capsule()
                    .fill(camera.micLevel > 0.85 ? Color.red : Color.accentColor)
                    .frame(width: max(6, g.size.width * CGFloat(camera.micLevel)))
            }
        }
        .frame(height: 10)
        .animation(.linear(duration: 0.1), value: camera.micLevel)
    }
}

// MARK: - Estúdio (gravar e transmitir na mesma tela)

enum StudioMode: String, Identifiable {
    case record, live
    var id: String { rawValue }
}
enum StudioTab: CaseIterable, Identifiable {
    case camera, audio, extra
    var id: Self { self }
}

struct StudioView: View {
    var allowLive: Bool = true
    var initialMode: StudioMode = .record
    var onFinished: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode: StudioMode = .record
    @State private var tab: StudioTab = .camera
    @State private var showPanel = true
    @State private var switching = false
    @State private var camera = CameraController()
    @State private var live = LiveController()
    @State private var settings = LiveSettings()
    @State private var presetStore = CameraPresetStore()
    @State private var showSavePreset = false
    @State private var presetName = ""
    @State private var showGrid = false
    @State private var focusPoint: CGPoint?
    @State private var zoomAtPinchStart: CGFloat?
    @State private var confirmStop = false

    static var isAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }

    private var busy: Bool { camera.isRecording || live.isBusy }

    // MARK: Corpo

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > 760
            ZStack {
                Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea()
                VStack(spacing: 10) {
                    topBar
                    if wide {
                        HStack(spacing: 10) {
                            if showPanel { panel.frame(width: 330) }
                            stage
                        }
                    } else {
                        stage
                        if showPanel { panel.frame(height: min(300, geo.size.height * 0.42)) }
                    }
                }
                .padding(10)
            }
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
        .alert("Encerrar a transmissão?", isPresented: $confirmStop) {
            Button("Encerrar", role: .destructive) { Task { await live.stop() } }
            Button("Continuar no ar", role: .cancel) {}
        }
        .task {
            camera.onFinished = { url in
                onFinished(url)
                dismiss()
            }
            if initialMode == .live && allowLive {
                mode = .live
                await live.prepare()
            } else {
                await camera.start()
            }
        }
        .onReceive(Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()) { _ in
            if mode == .record { camera.updateMeter() }
        }
        .onDisappear {
            camera.stop()
            Task { await live.shutdown() }
        }
    }

    // MARK: Barra de cima

    private var topBar: some View {
        HStack(spacing: 12) {
            iconButton("xmark") { dismiss() }.disabled(busy)
            iconButton("sidebar.left") { withAnimation { showPanel.toggle() } }
            Spacer(minLength: 4)
            if allowLive { modeSwitch }
            Spacer(minLength: 4)
            statusBadge
            Text(chipText)
                .font(.caption.bold().monospacedDigit())
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(.white.opacity(0.1), in: Capsule())
        }
        .foregroundStyle(.white)
    }

    private var chipText: String {
        switch mode {
        case .record: return "\(camera.is4K ? "4K" : "HD") · \(camera.fps) fps"
        case .live: return "\(live.quality.title) · \(live.vertical ? "vertical" : "horizontal")"
        }
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.body.weight(.semibold))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.1), in: Circle())
        }
    }

    private var modeSwitch: some View {
        HStack(spacing: 0) {
            modeButton("Gravar", icon: "record.circle", target: .record)
            modeButton("Ao vivo", icon: "dot.radiowaves.left.and.right", target: .live)
        }
        .padding(3)
        .background(.white.opacity(0.1), in: Capsule())
    }

    private func modeButton(_ title: String, icon: String, target: StudioMode) -> some View {
        Button {
            switchMode(target)
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(mode == target ? Color.accentColor : .clear, in: Capsule())
        }
        .disabled(busy || switching)
    }

    private func switchMode(_ new: StudioMode) {
        guard new != mode, !busy, !switching else { return }
        switching = true
        tab = .camera
        Task {
            if new == .live {
                camera.stop()
                mode = .live
                await live.prepare()
            } else {
                await live.shutdown()
                mode = .record
                await camera.start()
            }
            switching = false
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if mode == .record, camera.isRecording {
            HStack(spacing: 6) {
                Circle().fill(.white).frame(width: 8, height: 8)
                Text(timeText(camera.elapsed)).font(.caption.bold().monospacedDigit())
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.red, in: Capsule())
        } else if mode == .live, live.recording {
            HStack(spacing: 6) {
                Circle().fill(.white).frame(width: 8, height: 8)
                Text("GRAVANDO \(timeText(live.recElapsed))").font(.caption.bold().monospacedDigit())
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.red, in: Capsule())
        } else if mode == .live, live.state == .live {
            HStack(spacing: 6) {
                Circle().fill(.white).frame(width: 8, height: 8)
                Text("AO VIVO \(timeText(live.elapsed))").font(.caption.bold().monospacedDigit())
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.red, in: Capsule())
        } else if mode == .live, live.state == .connecting {
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.7)
                Text("Conectando…").font(.caption.bold())
            }
        }
    }

    // MARK: Palco (pré-visualização)

    private var stage: some View {
        ZStack {
            Color.black
            if mode == .record {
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
                        .stroke(Color.accentColor, lineWidth: 2)
                        .frame(width: 70, height: 70)
                        .position(p)
                        .allowsHitTesting(false)
                }
            } else {
                MTHKViewRepresentable(previewSource: live, videoGravity: .resizeAspect)
            }

            VStack(spacing: 8) {
                if let msg = overlayMessage {
                    Text(msg)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .padding(10)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                        .allowsHitTesting(false)
                }
                Spacer()
                actionBar
            }
            .padding(12)

            if camera.denied && mode == .record {
                Text("Permita a câmera em Ajustes → Apresenta Estúdio.")
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    guard mode == .record else { return }
                    if zoomAtPinchStart == nil { zoomAtPinchStart = camera.zoom }
                    camera.setZoom((zoomAtPinchStart ?? 1) * value.magnification)
                }
                .onEnded { _ in zoomAtPinchStart = nil }
        )
    }

    private var overlayMessage: String? {
        if mode == .record { return camera.note }
        if case .failed(let m) = live.state { return m }
        return live.warning
    }

    private var actionBar: some View {
        HStack {
            Button {
                if mode == .record { camera.flip() }
                else if live.layout == .pip { Task { await live.swapCameras() } }
                else { Task { await live.flipCamera() } }
            } label: {
                Image(systemName: mode == .live && live.layout == .pip ? "arrow.left.arrow.right" : "arrow.triangle.2.circlepath.camera")
                    .font(.title3)
                    .frame(width: 48, height: 48)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .disabled(mode == .record && camera.isRecording)
            .frame(maxWidth: .infinity, alignment: .leading)

            if mode == .record {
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
            } else {
                HStack(spacing: 12) {
                    recordSceneButton
                    liveButton
                }
            }

            Group {
                if mode == .record, let lens = camera.lenses.first(where: { $0.id == camera.currentLensID }) {
                    Text(lens.label)
                        .font(.footnote.bold())
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.black.opacity(0.45), in: Capsule())
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var recordSceneButton: some View {
        Button {
            if live.recording {
                Task {
                    if let url = await live.stopRecording() {
                        onFinished(url)
                        dismiss()
                    }
                }
            } else {
                Task { await live.startRecording() }
            }
        } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 3).frame(width: 52, height: 52)
                RoundedRectangle(cornerRadius: live.recording ? 5 : 20)
                    .fill(.red)
                    .frame(width: live.recording ? 20 : 40, height: live.recording ? 20 : 40)
            }
        }
        .disabled(live.state == .connecting)
    }

    @ViewBuilder
    private var liveButton: some View {
        if live.state == .live || live.state == .connecting {
            Button {
                if live.state == .live { confirmStop = true } else { Task { await live.stop() } }
            } label: {
                Label(live.state == .live ? "Encerrar" : "Cancelar", systemImage: "stop.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .background(.red, in: Capsule())
            }
        } else {
            Button {
                settings.save()
                Task { await live.start(settings.targets) }
            } label: {
                Label("Transmitir", systemImage: "dot.radiowaves.left.and.right")
                    .font(.headline)
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .background(settings.canStart ? Color.red : Color.gray.opacity(0.5), in: Capsule())
            }
            .disabled(!settings.canStart)
        }
    }

    // MARK: Painel

    private var panel: some View {
        VStack(spacing: 12) {
            tabBar
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch tab {
                    case .camera: mode == .record ? AnyView(recordCameraTab) : AnyView(liveCameraTab)
                    case .audio: audioTab
                    case .extra: mode == .record ? AnyView(presetsTab) : AnyView(destinationsTab)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 18))
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(StudioTab.allCases) { t in
                Button {
                    tab = t
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: icon(for: t)).font(.body)
                        Text(title(for: t)).font(.caption2.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(tab == t ? Color.accentColor : .white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                }
            }
        }
    }

    private func icon(for t: StudioTab) -> String {
        switch t {
        case .camera: return "camera"
        case .audio: return "mic"
        case .extra: return mode == .record ? "bookmark" : "dot.radiowaves.left.and.right"
        }
    }

    private func title(for t: StudioTab) -> String {
        switch t {
        case .camera: return "Câmera"
        case .audio: return "Áudio"
        case .extra: return mode == .record ? "Predefinições" : "Destinos"
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func chip(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(selected ? Color.accentColor : .white.opacity(0.1), in: Capsule())
                .foregroundStyle(.white)
        }
    }

    private func sliderRow(_ icon: String, value: Binding<Double>, range: ClosedRange<Double>, label: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
            Slider(value: value, in: range)
            Text(label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    // MARK: Aba Câmera (gravar)

    private var recordCameraTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("Lente") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(camera.lenses) { lens in
                            chip(lens.label, selected: lens.id == camera.currentLensID) { camera.use(lens.device) }
                        }
                    }
                }
            }
            section("Imagem") {
                sliderRow("sun.max", value: Binding(
                    get: { Double(camera.exposureBias) },
                    set: { camera.setExposure(Float($0)) }
                ), range: -2...2, label: String(format: "%+.1f", camera.exposureBias))
                sliderRow("plus.magnifyingglass", value: Binding(
                    get: { Double(camera.zoom) },
                    set: { camera.setZoom(CGFloat($0)) }
                ), range: 1...Double(max(camera.maxZoom, 1.01)), label: String(format: "%.1f×", Double(camera.zoom)))
                if camera.torchAvailable {
                    Toggle("Lanterna", isOn: Binding(get: { camera.torchOn }, set: { camera.setTorch($0) }))
                }
            }
            section("Modo") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(CameraMode.allCases) { m in
                        Button {
                            camera.setMode(m)
                        } label: {
                            Label(m.title, systemImage: m.icon)
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(m == camera.mode ? Color.accentColor : .white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                    }
                }
            }
            section("Qualidade") {
                Picker("Resolução", selection: Binding(get: { camera.is4K }, set: { camera.setQuality4K($0) })) {
                    Text("HD").tag(false)
                    Text("4K").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(camera.isRecording)
                Picker("Quadros", selection: Binding(get: { camera.fps }, set: { camera.setFrameRate($0) })) {
                    Text("24").tag(24)
                    Text("30").tag(30)
                    Text("60").tag(60)
                }
                .pickerStyle(.segmented)
                .disabled(camera.isRecording)
            }
            section("Composição") {
                Toggle("Grade de enquadramento", isOn: $showGrid)
                Button {
                    camera.showSystemEffects()
                } label: {
                    Label("Efeitos do sistema (Retrato, Luz de estúdio)", systemImage: "person.crop.circle.badge.moon")
                        .font(.footnote)
                }
            }
        }
    }

    // MARK: Aba Câmera (ao vivo)

    private var liveCameraTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("Cena") {
                HStack(spacing: 8) {
                    ForEach(SceneLayout.allCases) { l in
                        chip(l.title, selected: live.layout == l) { Task { await live.setLayout(l) } }
                    }
                }
                .disabled(live.isBusy || !live.dualSupported)
                if !live.dualSupported {
                    Text("Este aparelho não usa duas câmeras ao mesmo tempo.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if live.layout == .pip {
                    Button {
                        Task { await live.swapCameras() }
                    } label: {
                        Label("Trocar câmera grande e pequena", systemImage: "arrow.left.arrow.right")
                            .font(.footnote)
                    }
                }
            }
            section("Título na tela") {
                TextField("Ex.: Culto de domingo", text: Binding(
                    get: { live.lowerThird },
                    set: { v in Task { await live.setLowerThird(v) } }
                ))
                .textFieldStyle(.roundedBorder)
                Text("O texto aparece na parte de baixo da imagem. Deixe vazio para tirar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if live.layout == .single {
              section("Câmera") {
                HStack(spacing: 8) {
                    chip("Traseira", selected: live.position == .back) {
                        if live.position != .back { Task { await live.flipCamera() } }
                    }
                    chip("Frontal", selected: live.position == .front) {
                        if live.position != .front { Task { await live.flipCamera() } }
                    }
                }
                if live.position == .back {
                    Toggle("Lanterna", isOn: Binding(get: { live.torchOn }, set: { v in Task { await live.setTorch(v) } }))
                }
              }
            }
            section("Formato") {
                Picker("Formato", selection: Binding(
                    get: { live.vertical },
                    set: { v in Task { await live.setOrientation(vertical: v) } }
                )) {
                    Label("Horizontal", systemImage: "rectangle").tag(false)
                    Label("Vertical", systemImage: "rectangle.portrait").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(live.isBusy)
                Picker("Qualidade", selection: Binding(get: { live.quality }, set: { live.quality = $0 })) {
                    ForEach(LiveQuality.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(live.isBusy)
            }
        }
    }

    // MARK: Aba Áudio

    private var audioTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("Microfone") {
                if mode == .record {
                    MicMeter(camera: camera)
                    Toggle("Silenciar microfone", isOn: Binding(
                        get: { camera.micMuted },
                        set: { camera.setMicMuted($0) }
                    ))
                } else {
                    Toggle("Silenciar microfone", isOn: Binding(
                        get: { live.muted },
                        set: { v in Task { await live.setMuted(v) } }
                    ))
                    Text("O medidor de nível aparece no modo Gravar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Aba Predefinições (gravar)

    private var presetsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Predefinições da câmera") {
                if presetStore.presets.isEmpty {
                    Text("Nenhuma ainda. Ajuste a câmera e salve para usar depois.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(presetStore.presets) { p in
                    HStack {
                        Button {
                            camera.apply(p)
                        } label: {
                            Label(p.name, systemImage: "bookmark")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Button(role: .destructive) {
                            presetStore.remove(p.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                    .padding(10)
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            Button {
                presetName = ""
                showSavePreset = true
            } label: {
                Label("Salvar ajustes atuais", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    // MARK: Aba Destinos (ao vivo)

    private var destinationsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(LiveDestination.enabled) { d in
                destinationBox(d)
            }
            Toggle("Salvar uma cópia na galeria ao encerrar", isOn: Binding(
                get: { live.saveCopy },
                set: { live.saveCopy = $0 }
            ))
            Text("Mantenha o app aberto na frente durante a transmissão.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(live.isBusy)
    }

    @ViewBuilder
    private func destinationBox(_ d: LiveDestination) -> some View {
        let isOn = settings.enabled.contains(d)
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { settings.enabled.contains(d) },
                set: { if $0 { settings.enabled.insert(d) } else { settings.enabled.remove(d) } }
            )) {
                Label(d.title, systemImage: "dot.radiowaves.left.and.right").font(.headline)
            }
            if isOn {
                Text(d.help).font(.caption).foregroundStyle(.secondary)
                TextField("Servidor", text: Binding(get: { settings.servers[d] ?? d.defaultServer }, set: { settings.servers[d] = $0 }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Group {
                        if settings.showKey {
                            TextField("Chave de transmissão", text: Binding(get: { settings.keys[d] ?? "" }, set: { settings.keys[d] = $0 }))
                        } else {
                            SecureField("Chave de transmissão", text: Binding(get: { settings.keys[d] ?? "" }, set: { settings.keys[d] = $0 }))
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    Button { settings.showKey.toggle() } label: { Image(systemName: settings.showKey ? "eye.slash" : "eye") }
                }
            }
        }
        .padding(10)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Auxiliares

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
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }
}
