import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AudioEditorView: View {
    let projectID: UUID

    @Environment(ProjectStore.self) private var store
    @State private var preview = PreviewModel()
    @State private var waves = WaveformStore.shared
    @State private var recorder = VoiceRecorder()
    @State private var selectedID: UUID?
    @State private var showImporter = false
    @State private var showMusicImporter = false
    @State private var micDenied = false
    @State private var working = false

    @State private var exporting = false
    @State private var exportProgress: Float = 0
    @State private var exportedURL: URL?
    @State private var exportError: String?

    private var project: Project? { store.project(projectID) }

    var body: some View {
        Group {
            if let project {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        transport(project)
                        timeline(project)
                        actions(project)
                        if let clip = project.tracks.first(where: { $0.id == selectedID }) {
                            inspector(project, clip)
                        } else if !project.tracks.isEmpty {
                            Text("Toque num trecho para editar.").foregroundStyle(.secondary)
                        }
                        musicSection(project)
                        exportSection(project)
                    }
                    .padding(20)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .navigationTitle(project.name)
                .navigationBarTitleDisplayMode(.inline)
                .task(id: project.updated) {
                    await preview.reloadAudio(project)
                }
            } else {
                ContentUnavailableView("Projeto não encontrado", systemImage: "questionmark.folder")
            }
        }
        .onDisappear { preview.player.pause() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await importFiles(urls) }
        }
        .alert("Microfone bloqueado", isPresented: $micDenied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Ative o microfone em Ajustes → Apresenta Estúdio.")
        }
    }

    // MARK: Reprodução

    private func transport(_ project: Project) -> some View {
        HStack(spacing: 12) {
            Button {
                preview.toggle()
            } label: {
                Image(systemName: preview.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 44))
            }
            .disabled(preview.duration == 0)
            Slider(
                value: Binding(
                    get: { min(preview.time, max(preview.duration, 0.01)) },
                    set: { preview.seek(to: $0) }
                ),
                in: 0...max(preview.duration, 0.01)
            )
            Text(timeString(preview.time) + " / " + timeString(preview.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Linha do tempo

    @ViewBuilder
    private func timeline(_ project: Project) -> some View {
        if project.tracks.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.secondary)
                Text("Grave a sua voz ou importe um áudio para começar.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(project.tracks) { clip in
                        clipBlock(clip, selected: clip.id == selectedID)
                            .onTapGesture { selectedID = clip.id }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func clipBlock(_ clip: AudioClip, selected: Bool) -> some View {
        let width = max(110, clip.length * 24)
        return VStack(alignment: .leading, spacing: 4) {
            ZStack {
                Color.white.opacity(0.06)
                if let peaks = waves.cache[clip.file] {
                    WaveformView(
                        peaks: peaks,
                        from: clip.trimStart / max(clip.sourceDuration, 0.01),
                        to: clip.trimEnd / max(clip.sourceDuration, 0.01)
                    )
                    .padding(.vertical, 4)
                }
            }
            .frame(width: width, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? Color.accentColor : .white.opacity(0.15), lineWidth: selected ? 3 : 1)
            )
            Text(clip.name).font(.caption).lineLimit(1).frame(width: width, alignment: .leading)
            Text(timeString(clip.length)).font(.caption2).foregroundStyle(.secondary)
        }
        .task(id: clip.file) { await waves.load(clip.file) }
    }

    // MARK: Ações

    private func actions(_ project: Project) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await toggleRecording(project) }
            } label: {
                Label(
                    recorder.isRecording ? "Parar \(timeString(recorder.elapsed))" : "Gravar",
                    systemImage: recorder.isRecording ? "stop.circle.fill" : "mic.fill"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(recorder.isRecording ? .red : .accentColor)

            Button {
                showImporter = true
            } label: {
                Label("Importar", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.bordered)

            Button {
                splitAtPlayhead(project)
            } label: {
                Label("Dividir aqui", systemImage: "scissors")
            }
            .buttonStyle(.bordered)
            .disabled(project.tracks.isEmpty)

            if working { ProgressView() }
        }
    }

    // MARK: Inspetor do trecho

    @ViewBuilder
    private func inspector(_ project: Project, _ clip: AudioClip) -> some View {
        let pid = project.id
        let cid = clip.id
        VStack(alignment: .leading, spacing: 14) {
            Text(clip.name).font(.headline)

            // Forma de onda do arquivo todo, com a parte cortada escurecida
            ZStack {
                Color.white.opacity(0.06)
                if let peaks = waves.cache[clip.file] {
                    WaveformView(peaks: peaks)
                        .padding(.vertical, 6)
                }
                GeometryReader { g in
                    let w = g.size.width
                    let a = w * clip.trimStart / max(clip.sourceDuration, 0.01)
                    let b = w * clip.trimEnd / max(clip.sourceDuration, 0.01)
                    Rectangle().fill(.black.opacity(0.6)).frame(width: a)
                    Rectangle().fill(.black.opacity(0.6)).frame(width: max(0, w - b)).offset(x: b)
                }
            }
            .frame(height: 90)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            labeled("Início: \(timeString(clip.trimStart))") {
                Slider(
                    value: Binding(
                        get: { clip.trimStart },
                        set: { v in store.mutateAudioClip(pid, cid) { $0.trimStart = min(v, $0.trimEnd - 0.2) } }
                    ),
                    in: 0...max(clip.sourceDuration - 0.2, 0.2)
                )
            }
            labeled("Fim: \(timeString(clip.trimEnd))") {
                Slider(
                    value: Binding(
                        get: { clip.trimEnd },
                        set: { v in store.mutateAudioClip(pid, cid) { $0.trimEnd = max(v, $0.trimStart + 0.2) } }
                    ),
                    in: 0.2...max(clip.sourceDuration, 0.2)
                )
            }
            labeled("Volume: \(Int(clip.volume * 100))%") {
                Slider(
                    value: Binding(
                        get: { clip.volume },
                        set: { v in store.mutateAudioClip(pid, cid) { $0.volume = v } }
                    ),
                    in: 0...2
                )
            }
            labeled("Entrada suave: \(String(format: "%.1f", clip.fadeIn)) s") {
                Slider(
                    value: Binding(
                        get: { clip.fadeIn },
                        set: { v in store.mutateAudioClip(pid, cid) { $0.fadeIn = min(v, $0.length / 2) } }
                    ),
                    in: 0...3
                )
            }
            labeled("Saída suave: \(String(format: "%.1f", clip.fadeOut)) s") {
                Slider(
                    value: Binding(
                        get: { clip.fadeOut },
                        set: { v in store.mutateAudioClip(pid, cid) { $0.fadeOut = min(v, $0.length / 2) } }
                    ),
                    in: 0...3
                )
            }

            labeled("Limpeza de ruído") {
                CleanPicker(level: clip.cleanLevel ?? 0) { v in
                    store.mutateAudioClip(pid, cid) { $0.cleanLevel = v }
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await normalise(project, clip) }
                } label: {
                    Label("Normalizar volume", systemImage: "waveform.badge.plus")
                }
                Button { moveClip(project, clip, by: -1) } label: { Label("Antes", systemImage: "arrow.left") }
                Button { moveClip(project, clip, by: 1) } label: { Label("Depois", systemImage: "arrow.right") }
            }
            .buttonStyle(.bordered)

            Button(role: .destructive) {
                deleteClip(project, clip)
            } label: {
                Label("Excluir trecho", systemImage: "trash")
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            content()
        }
    }

    // MARK: Música de fundo

    @ViewBuilder
    private func musicSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Música de fundo").font(.headline)
                Spacer()
                Button {
                    showMusicImporter = true
                } label: {
                    Label("Adicionar", systemImage: "music.note")
                }
                .buttonStyle(.bordered)
            }
            if project.audios.isEmpty {
                Text("A música toca por baixo das suas gravações e abaixa sozinha quando você fala.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(project.audios) { item in
                musicRow(project, item)
            }
        }
        .fileImporter(isPresented: $showMusicImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await importMusic(urls) }
        }
    }

    private func musicRow(_ project: Project, _ item: AudioItem) -> some View {
        let pid = project.id
        let aid = item.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "music.note")
                Text(item.name).lineLimit(1)
                Spacer()
                Button(role: .destructive) {
                    Cleaner.purge(file: item.file)
                    Media.remove(item.file)
                    store.mutate(pid) { $0.audios.removeAll { $0.id == aid } }
                } label: {
                    Image(systemName: "trash")
                }
            }
            labeled("Volume: \(Int(item.volume * 100))%") {
                Slider(
                    value: Binding(
                        get: { item.volume },
                        set: { v in store.mutateAudio(pid, aid) { $0.volume = v } }
                    ),
                    in: 0...1.5
                )
            }
            labeled("Começa em: \(String(format: "%.1f", item.offset)) s") {
                Slider(
                    value: Binding(
                        get: { item.offset },
                        set: { v in store.mutateAudio(pid, aid) { $0.offset = v } }
                    ),
                    in: 0...max(project.totalDuration, 0.5)
                )
            }
            Toggle("Abaixar quando houver voz", isOn: Binding(
                get: { item.shouldDuck },
                set: { v in store.mutateAudio(pid, aid) { $0.duck = v } }
            ))
        }
        .padding(14)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    private func importMusic(_ urls: [URL]) async {
        working = true
        defer { working = false }
        for url in urls {
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            let name = url.deletingPathExtension().lastPathComponent
            if var item = await MediaImport.audioItem(from: url, kind: .music, name: name) {
                item.volume = 0.5
                store.mutate(projectID) { $0.audios.append(item) }
            }
        }
    }

    // MARK: Exportar

    @ViewBuilder
    private func exportSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Exportar").font(.headline)
            Text("Arquivo M4A (AAC), com os cortes, volumes e fades aplicados. Duração: \(timeString(project.totalDuration)).")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button {
                Task { await runExport(project) }
            } label: {
                Label(exporting ? "Exportando…" : "Exportar áudio", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .disabled(exporting || project.tracks.isEmpty)
            if exporting { ProgressView(value: Double(exportProgress)) }
            if let exportError { Text(exportError).foregroundStyle(.red) }
            if let url = exportedURL {
                ShareLink(item: url) {
                    Label("Compartilhar ou salvar em Arquivos", systemImage: "square.and.arrow.up.on.square")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func runExport(_ project: Project) async {
        preview.player.pause()
        exporting = true
        exportProgress = 0
        exportError = nil
        exportedURL = nil
        defer { exporting = false }
        do {
            exportedURL = try await AudioCompositor.export(project) { exportProgress = $0 }
        } catch {
            exportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: Edição

    private func splitAtPlayhead(_ project: Project) {
        var start = 0.0
        for clip in project.tracks {
            let end = start + clip.length
            if preview.time > start + 0.2, preview.time < end - 0.2 {
                let offset = preview.time - start
                store.mutate(project.id) { p in
                    var list = p.audioClips ?? []
                    guard let i = list.firstIndex(where: { $0.id == clip.id }) else { return }
                    var first = list[i]
                    var second = list[i]
                    second.id = UUID()
                    first.trimEnd = first.trimStart + offset
                    first.fadeOut = 0
                    second.trimStart = second.trimStart + offset
                    second.fadeIn = 0
                    list[i] = first
                    list.insert(second, at: i + 1)
                    p.audioClips = list
                }
                selectedID = clip.id
                return
            }
            start = end
        }
    }

    private func moveClip(_ project: Project, _ clip: AudioClip, by delta: Int) {
        store.mutate(project.id) { p in
            var list = p.audioClips ?? []
            guard let i = list.firstIndex(where: { $0.id == clip.id }) else { return }
            let j = i + delta
            guard list.indices.contains(j) else { return }
            list.swapAt(i, j)
            p.audioClips = list
        }
    }

    private func deleteClip(_ project: Project, _ clip: AudioClip) {
        selectedID = nil
        let stillUsed = project.tracks.contains { $0.id != clip.id && $0.file == clip.file }
        if !stillUsed {
            Cleaner.purge(file: clip.file)
            Media.remove(clip.file)
        }
        store.mutate(project.id) { p in
            p.audioClips = (p.audioClips ?? []).filter { $0.id != clip.id }
        }
    }

    private func normalise(_ project: Project, _ clip: AudioClip) async {
        working = true
        defer { working = false }
        let top = await Waveform.peak(url: Media.url(clip.file), start: clip.trimStart, end: clip.trimEnd)
        guard top > 0.01 else { return }
        let gain = min(3.0, Double(0.89 / top))   // deixa o pico perto de -1 dB
        store.mutateAudioClip(project.id, clip.id) { $0.volume = gain }
    }

    // MARK: Entrada

    private func toggleRecording(_ project: Project) async {
        if recorder.isRecording {
            guard let url = recorder.stop() else { return }
            let n = project.tracks.count + 1
            await addClip(from: url, name: "Gravação \(n)")
            try? FileManager.default.removeItem(at: url)
        } else {
            preview.player.pause()
            if await recorder.start() == false { micDenied = true }
        }
    }

    private func importFiles(_ urls: [URL]) async {
        working = true
        defer { working = false }
        for url in urls {
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            await addClip(from: url, name: url.deletingPathExtension().lastPathComponent)
        }
    }

    private func addClip(from url: URL, name: String) async {
        guard let item = await MediaImport.audioItem(from: url, kind: .voice, name: name) else { return }
        let clip = AudioClip(file: item.file, name: name, sourceDuration: item.sourceDuration, trimEnd: item.sourceDuration)
        store.mutate(projectID) { p in
            var list = p.audioClips ?? []
            list.append(clip)
            p.audioClips = list
        }
        selectedID = clip.id
    }

    private func timeString(_ s: Double) -> String {
        let t = Int(max(0, s).rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}
