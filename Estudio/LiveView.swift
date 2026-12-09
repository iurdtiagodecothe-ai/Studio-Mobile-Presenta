import HaishinKit
import SwiftUI

/// Tela "Ao vivo": escolhe o destino, cola a chave e transmite.
struct LiveView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var live = LiveController()
    @State private var enabled: Set<LiveDestination> = [.youtube]
    @State private var servers: [LiveDestination: String] = [:]
    @State private var keys: [LiveDestination: String] = [:]
    @State private var showKey = false
    @State private var confirmStop = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MTHKViewRepresentable(previewSource: live, videoGravity: .resizeAspect)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer()
                if let message = failureText {
                    Text(message)
                        .font(.footnote)
                        .padding(10)
                        .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                bottomPanel
            }
        }
        .preferredColorScheme(.dark)
        .task {
            loadSaved()
            await live.prepare()
        }
        .onDisappear {
            Task { await live.shutdown() }
        }
        .alert("Encerrar a transmissão?", isPresented: $confirmStop) {
            Button("Encerrar", role: .destructive) { Task { await live.stop() } }
            Button("Continuar no ar", role: .cancel) {}
        }
    }

    private var failureText: String? {
        if case .failed(let m) = live.state { return m }
        return live.warning
    }

    // MARK: Barra de cima

    private var topBar: some View {
        HStack(spacing: 16) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark").font(.title3)
            }
            .disabled(live.isBusy)

            statusBadge

            Spacer()

            Button {
                Task { await live.setMuted(!live.muted) }
            } label: {
                Image(systemName: live.muted ? "mic.slash.fill" : "mic.fill").font(.title3)
            }
            if live.position == .back {
                Button {
                    Task { await live.setTorch(!live.torchOn) }
                } label: {
                    Image(systemName: live.torchOn ? "bolt.fill" : "bolt.slash").font(.title3)
                }
            }
            Button {
                Task { await live.flipCamera() }
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title3)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.35))
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch live.state {
        case .live:
            HStack(spacing: 6) {
                Circle().fill(.white).frame(width: 8, height: 8)
                Text("AO VIVO \(timeText(live.elapsed))").font(.caption.bold().monospacedDigit())
                if live.fps > 0 { Text("\(live.fps) fps").font(.caption2) }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.red, in: Capsule())
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.7)
                Text("Conectando…").font(.caption.bold())
            }
        default:
            EmptyView()
        }
    }

    // MARK: Painel de baixo

    @ViewBuilder
    private var bottomPanel: some View {
        VStack(spacing: 12) {
            if live.isBusy {
                Button {
                    if live.state == .live { confirmStop = true } else { Task { await live.stop() } }
                } label: {
                    Label(live.state == .live ? "Encerrar transmissão" : "Cancelar", systemImage: "stop.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
            } else {
                setupForm
            }
        }
        .padding(16)
        .frame(maxWidth: 560)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private var setupForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(LiveDestination.enabled) { d in
                destinationBox(d)
            }

            HStack {
                Picker("Qualidade", selection: Binding(get: { live.quality }, set: { live.quality = $0 })) {
                    ForEach(LiveQuality.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Formato", selection: Binding(
                    get: { live.vertical },
                    set: { v in Task { await live.setOrientation(vertical: v) } }
                )) {
                    Image(systemName: "rectangle").tag(false)
                    Image(systemName: "rectangle.portrait").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 120)
            }

            Button {
                save()
                let targets = LiveDestination.enabled.filter { enabled.contains($0) }.map {
                    LiveController.Target(name: $0.title, server: servers[$0] ?? $0.defaultServer, key: keys[$0] ?? "")
                }
                Task { await live.start(targets) }
            } label: {
                Label("Transmitir ao vivo", systemImage: "dot.radiowaves.left.and.right")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(!canStart)
        }
    }

    private var canStart: Bool {
        let on = LiveDestination.enabled.filter { enabled.contains($0) }
        return !on.isEmpty && on.allSatisfy { !(keys[$0] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    @ViewBuilder
    private func destinationBox(_ d: LiveDestination) -> some View {
        let isOn = enabled.contains(d)
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { enabled.contains(d) },
                set: { if $0 { enabled.insert(d) } else { enabled.remove(d) } }
            )) {
                Label(d.title, systemImage: "dot.radiowaves.left.and.right").font(.headline)
            }
            if isOn {
                Text(d.help).font(.caption).foregroundStyle(.secondary)
                TextField("Servidor", text: Binding(get: { servers[d] ?? d.defaultServer }, set: { servers[d] = $0 }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Group {
                        if showKey {
                            TextField("Chave de transmissão", text: Binding(get: { keys[d] ?? "" }, set: { keys[d] = $0 }))
                        } else {
                            SecureField("Chave de transmissão", text: Binding(get: { keys[d] ?? "" }, set: { keys[d] = $0 }))
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    Button { showKey.toggle() } label: { Image(systemName: showKey ? "eye.slash" : "eye") }
                }
            }
        }
    }

    // MARK: Dados salvos

    private func loadSaved() {
        let ud = UserDefaults.standard
        var on: Set<LiveDestination> = []
        for d in LiveDestination.enabled {
            servers[d] = ud.string(forKey: d.serverKey) ?? d.defaultServer
            keys[d] = SecretStore.get(d.secretKey)
            if ud.object(forKey: d.onKey) == nil ? d == .youtube : ud.bool(forKey: d.onKey) { on.insert(d) }
        }
        enabled = on
    }

    private func save() {
        let ud = UserDefaults.standard
        for d in LiveDestination.enabled {
            ud.set(servers[d] ?? d.defaultServer, forKey: d.serverKey)
            ud.set(enabled.contains(d), forKey: d.onKey)
            SecretStore.set(keys[d] ?? "", for: d.secretKey)
        }
    }

    private func timeText(_ s: Double) -> String {
        let t = Int(s)
        return String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
    }
}
