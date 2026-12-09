import HaishinKit
import SwiftUI

/// Tela "Ao vivo": escolhe o destino, cola a chave e transmite.
struct LiveView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var live = LiveController()
    @State private var destination: LiveDestination = .youtube
    @State private var server = ""
    @State private var key = ""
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
                if case .failed(let message) = live.state {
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
        .onChange(of: destination) { _, _ in loadSaved() }
        .alert("Encerrar a transmissão?", isPresented: $confirmStop) {
            Button("Encerrar", role: .destructive) { Task { await live.stop() } }
            Button("Continuar no ar", role: .cancel) {}
        }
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
            if LiveDestination.enabled.count > 1 {
                Picker("Destino", selection: $destination) {
                    ForEach(LiveDestination.enabled) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            } else {
                Label(destination.title, systemImage: "dot.radiowaves.left.and.right").font(.headline)
            }
            Text(destination.help)
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Servidor", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            HStack {
                Group {
                    if showKey {
                        TextField("Chave de transmissão", text: $key)
                    } else {
                        SecureField("Chave de transmissão", text: $key)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                Button {
                    showKey.toggle()
                } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                }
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
                Task { await live.start(server: server, key: key) }
            } label: {
                Label("Transmitir ao vivo", systemImage: "dot.radiowaves.left.and.right")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    // MARK: Dados salvos

    private func loadSaved() {
        server = UserDefaults.standard.string(forKey: destination.serverKey) ?? destination.defaultServer
        key = SecretStore.get(destination.secretKey)
    }

    private func save() {
        UserDefaults.standard.set(server, forKey: destination.serverKey)
        SecretStore.set(key, for: destination.secretKey)
    }

    private func timeText(_ s: Double) -> String {
        let t = Int(s)
        return String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
    }
}
