import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private enum Tab: String, CaseIterable, Identifiable {
    case clips = "Clipes"
    case audio = "Áudio"
    case export = "Exportar"
    var id: String { rawValue }
}

@MainActor
struct EditorView: View {
    let projectID: UUID

    @Environment(ProjectStore.self) private var store
    @State private var preview = PreviewModel()
    @State private var tab: Tab = .clips
    @State private var selectedID: UUID?
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var showCamera = false
    @State private var showMusicImporter = false
    @State private var recorder = VoiceRecorder()
    @State private var micDenied = false

    // Exportação
    @State private var exporting = false
    @State private var exportProgress: Float = 0
    @State private var exportedURL: URL?
    @State private var exportError: String?
    @State private var savedToPhotos = false
    @State private var exportFormat: ExportFormat = .vertical
    @State private var exportQuality: ExportQuality = .high
    @State private var autoBusy: String?
    @State private var autoNote: String?
    @State private var captionLocale = "pt-BR"

    private var project: Project? { store.project(projectID) }

    var body: some View {
        Group {
            if let project {
                GeometryReader { geo in
                    if geo.size.width > 760 {
                        HStack(alignment: .top, spacing: 20) {
                            previewColumn(project)
                                .frame(width: min(geo.size.width * 0.34, 380))
                            controls(project)
                        }
                        .padding(20)
                    } else {
                        ScrollView {
                            VStack(spacing: 16) {
                                previewColumn(project)
                                    .frame(maxWidth: 260)
                                controls(project)
                            }
                            .padding(16)
                        }
                    }
                }
                .navigationTitle(project.name)
                .navigationBarTitleDisplayMode(.inline)
                .task(id: project.updated) {
                    await preview.reload(project)
                }
            } else {
                ContentUnavailableView("Projeto não encontrado", systemImage: "questionmark.folder")
            }
        }
        .onDisappear { preview.player.pause() }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await importPicked(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            StudioView(allowLive: false) { url in
                Task {
                    await addMovie(from: url)
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        .fileImporter(isPresented: $showMusicImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await importMusic(urls) }
        }
        .alert("Microfone bloqueado", isPresented: $micDenied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Ative o microfone em Ajustes → Apresenta Estúdio.")
        }
    }

    // MARK: Pré-visualização

    @ViewBuilder
    private func previewColumn(_ project: Project) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                VideoPlayer(player: preview.player)
                    .allowsHitTesting(false)
                if let clip = currentClip(project),
                   !clip.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    CaptionPreview(clip: clip)
                }
                if preview.busy {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Preparando…").font(.caption)
                    }
                    .padding(12)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                }
                if let msg = preview.error {
                    Text(msg).font(.footnote).foregroundStyle(.secondary).padding()
                }
            }
            .aspectRatio(9 / 16, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.12)))

            HStack(spacing: 12) {
                Button {
                    preview.toggle()
                } label: {
                    Image(systemName: preview.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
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
    }

    private func currentClip(_ project: Project) -> Clip? {
        let items = project.timeline()
        if let hit = items.last(where: { preview.time >= $0.start - 0.001 && preview.time < $0.end }) {
            return hit.clip
        }
        return items.last?.clip
    }

    // MARK: Controles

    @ViewBuilder
    private func controls(_ project: Project) -> some View {
        VStack(spacing: 14) {
            Picker("Seção", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            ScrollView {
                switch tab {
                case .clips: clipsTab(project)
                case .audio: audioTab(project)
                case .export: exportTab(project)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Aba Clipes

    @ViewBuilder
    private func clipsTab(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                PhotosPicker(selection: $photoItems, matching: .any(of: [.images, .videos])) {
                    Label("Fotos e vídeos", systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.borderedProminent)
                if StudioView.isAvailable {
                    Button {
                        showCamera = true
                    } label: {
                        Label("Gravar", systemImage: "video.fill")
                    }
                    .buttonStyle(.bordered)
                }
                if importing { ProgressView() }
            }

            if project.clips.isEmpty {
                Text("Adicione fotos ou vídeos para montar o seu vídeo vertical (9:16).")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(project.clips) { clip in
                            clipTile(clip, selected: clip.id == selectedID)
                                .onTapGesture { selectedID = clip.id }
                        }
                    }
                    .padding(.vertical, 4)
                }
                labeled("Modelos (aplicam a todos os clipes)") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(VideoTemplate.all) { t in
                                Button {
                                    store.mutate(project.id) { t.apply(to: &$0) }
                                } label: {
                                    Label(t.name, systemImage: t.icon)
                                        .font(.footnote.weight(.semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(.white.opacity(0.1), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                if let clip = project.clips.first(where: { $0.id == selectedID }) {
                    clipInspector(project, clip)
                } else {
                    Text("Toque num clipe para editar.").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func clipTile(_ clip: Clip, selected: Bool) -> some View {
        ZStack(alignment: .bottomTrailing) {
            PosterView(file: clip.posterFile)
                .frame(width: 80, height: 142)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(String(format: "%.1f s", clip.length))
                .font(.caption2.monospacedDigit())
                .padding(3)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                .padding(4)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(selected ? Color.accentColor : .white.opacity(0.15), lineWidth: selected ? 3 : 1)
        )
    }

    @ViewBuilder
    private func clipInspector(_ project: Project, _ clip: Clip) -> some View {
        let pid = project.id
        let cid = clip.id
        VStack(alignment: .leading, spacing: 14) {
            if clip.isPhoto {
                labeled("Duração: \(String(format: "%.1f", clip.length)) s") {
                    Slider(
                        value: Binding(
                            get: { clip.length },
                            set: { v in store.mutateClip(pid, cid) { $0.trimEnd = $0.trimStart + v } }
                        ),
                        in: 1...MediaImport.stillSeconds
                    )
                }
            } else {
                labeled("Início: \(String(format: "%.1f", clip.trimStart)) s") {
                    Slider(
                        value: Binding(
                            get: { clip.trimStart },
                            set: { v in store.mutateClip(pid, cid) { $0.trimStart = min(v, $0.trimEnd - 0.5) } }
                        ),
                        in: 0...max(clip.sourceDuration - 0.5, 0.5)
                    )
                }
                labeled("Fim: \(String(format: "%.1f", clip.trimEnd)) s") {
                    Slider(
                        value: Binding(
                            get: { clip.trimEnd },
                            set: { v in store.mutateClip(pid, cid) { $0.trimEnd = max(v, $0.trimStart + 0.5) } }
                        ),
                        in: 0.5...max(clip.sourceDuration, 0.5)
                    )
                }
                Toggle("Silenciar som do clipe", isOn: Binding(
                    get: { clip.muted },
                    set: { v in store.mutateClip(pid, cid) { $0.muted = v } }
                ))
                if !clip.muted {
                    labeled("Limpeza de ruído do som") {
                        CleanPicker(level: clip.cleanLevel ?? 0) { v in
                            store.mutateClip(pid, cid) { $0.cleanLevel = v }
                        }
                    }
                }
            }

            if !clip.isPhoto {
                labeled("Edição automática") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Button {
                                Task { await runAutoCaptions(project, clip) }
                            } label: {
                                Label("Legendas automáticas", systemImage: "captions.bubble")
                            }
                            Button {
                                Task { await runCutSilence(project, clip) }
                            } label: {
                                Label("Cortar silêncios", systemImage: "scissors")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(autoBusy != nil)
                        Picker("Idioma da fala", selection: $captionLocale) {
                            Text("Português").tag("pt-BR")
                            Text("English").tag("en-GB")
                            Text("Español").tag("es-ES")
                        }
                        .pickerStyle(.segmented)
                        if let autoBusy {
                            HStack { ProgressView(); Text(autoBusy).font(.footnote) }
                        }
                        if let autoNote {
                            Text(autoNote).font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("Dividem o clipe em partes. Legendas funcionam melhor em clipes de até 1 minuto.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            if let idx = project.clips.firstIndex(where: { $0.id == cid }), idx > 0 {
                labeled("Transição ao entrar (0,5 s)") {
                    Picker("Transição", selection: Binding(
                        get: { clip.transition },
                        set: { v in store.mutateClip(pid, cid) { $0.transitionIn = v } }
                    )) {
                        ForEach(TransitionKind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
            }

            labeled("Look") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Look.allCases) { look in
                            LookThumb(posterFile: clip.posterFile, look: look, selected: (clip.grade?.look ?? .none) == look)
                                .onTapGesture {
                                    store.mutateClip(pid, cid) {
                                        var g = $0.grade ?? Grade()
                                        g.look = look
                                        $0.grade = g
                                    }
                                }
                        }
                    }
                    .padding(.vertical, 2)
                }
                DisclosureGroup("Ajustes finos") {
                    GradeEditor(grade: clip.grade ?? Grade()) { b, c, s, w in
                        store.mutateClip(pid, cid) {
                            var g = $0.grade ?? Grade()
                            g.brightness = b; g.contrast = c; g.saturation = s; g.warmth = w
                            $0.grade = g
                        }
                    }
                    .id(cid)
                }
                Button {
                    let g = clip.grade ?? Grade()
                    store.mutate(pid) { p in
                        for i in p.clips.indices { p.clips[i].grade = g }
                    }
                } label: {
                    Label("Aplicar este look a todos os clipes", systemImage: "square.stack.3d.up")
                }
                .buttonStyle(.bordered)
            }

            labeled("Legenda") {
                TextField("Texto na tela", text: Binding(
                    get: { clip.caption },
                    set: { v in store.mutateClip(pid, cid) { $0.caption = v } }
                ), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                Picker("Posição", selection: Binding(
                    get: { clip.captionPosition },
                    set: { v in store.mutateClip(pid, cid) { $0.captionPosition = v } }
                )) {
                    Text("Topo").tag(0)
                    Text("Centro").tag(1)
                    Text("Baixo").tag(2)
                }
                .pickerStyle(.segmented)
                HStack {
                    Picker("Estilo", selection: Binding(
                        get: { clip.style },
                        set: { v in store.mutateClip(pid, cid) { $0.captionStyle = v } }
                    )) {
                        ForEach(CaptionStyle.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Animação", selection: Binding(
                        get: { clip.anim },
                        set: { v in store.mutateClip(pid, cid) { $0.captionAnim = v } }
                    )) {
                        ForEach(CaptionAnim.allCases) { Text($0.title).tag($0) }
                    }
                }
                .pickerStyle(.menu)
                Picker("Tamanho", selection: Binding(
                    get: { clip.sizeIndex },
                    set: { v in store.mutateClip(pid, cid) { $0.captionSize = v } }
                )) {
                    Text("Pequena").tag(0)
                    Text("Média").tag(1)
                    Text("Grande").tag(2)
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: 12) {
                Button { moveClip(project, clip, by: -1) } label: { Label("Antes", systemImage: "arrow.left") }
                Button { moveClip(project, clip, by: 1) } label: { Label("Depois", systemImage: "arrow.right") }
                Spacer()
                Button(role: .destructive) { deleteClip(project, clip) } label: { Label("Excluir", systemImage: "trash") }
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

    private func replaceClip(_ project: Project, _ clip: Clip, with new: [Clip]) {
        store.mutate(project.id) { p in
            guard let i = p.clips.firstIndex(where: { $0.id == clip.id }) else { return }
            p.clips.replaceSubrange(i...i, with: new)
        }
        selectedID = new.first?.id
    }

    private func runAutoCaptions(_ project: Project, _ clip: Clip) async {
        autoNote = nil
        autoBusy = "Ouvindo a fala…"
        defer { autoBusy = nil }
        do {
            let phrases = try await AutoEdit.transcribe(clip, localeID: captionLocale)
            let new = AutoEdit.clips(from: phrases, base: clip)
            replaceClip(project, clip, with: new)
            autoNote = "Criei \(new.count) legendas. Revise o texto de cada clipe."
        } catch {
            autoNote = (error as? LocalizedError)?.errorDescription ?? "Não foi possível criar as legendas."
        }
    }

    private func runCutSilence(_ project: Project, _ clip: Clip) async {
        autoNote = nil
        autoBusy = "Procurando silêncios…"
        defer { autoBusy = nil }
        guard let ranges = await AutoEdit.voicedRanges(of: clip) else {
            autoNote = "Não encontrei silêncios para cortar neste clipe."
            return
        }
        let new = AutoEdit.clips(from: ranges, base: clip)
        let before = clip.length
        replaceClip(project, clip, with: new)
        let after = new.reduce(0) { $0 + $1.length }
        autoNote = String(format: "Tirei %.1f s de silêncio (%d trechos).", before - after, new.count)
    }

    private func moveClip(_ project: Project, _ clip: Clip, by delta: Int) {
        store.mutate(project.id) { p in
            guard let i = p.clips.firstIndex(where: { $0.id == clip.id }) else { return }
            let j = i + delta
            guard p.clips.indices.contains(j) else { return }
            p.clips.swapAt(i, j)
        }
    }

    private func deleteClip(_ project: Project, _ clip: Clip) {
        let shared = project.clips.contains { $0.id != clip.id && $0.file == clip.file }
        if !shared {
            Grading.purge(file: clip.file)
            Cleaner.purge(file: clip.file)
            Media.remove(clip.file)
            Media.remove(clip.posterFile)
        }
        selectedID = nil
        store.mutate(project.id) { $0.clips.removeAll { $0.id == clip.id } }
    }

    // MARK: Aba Áudio

    @ViewBuilder
    private func audioTab(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button {
                    showMusicImporter = true
                } label: {
                    Label("Música", systemImage: "music.note")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    Task { await toggleRecording(project) }
                } label: {
                    Label(
                        recorder.isRecording ? "Parar \(timeString(recorder.elapsed))" : "Gravar voz",
                        systemImage: recorder.isRecording ? "stop.circle.fill" : "mic.fill"
                    )
                }
                .buttonStyle(.bordered)
                .tint(recorder.isRecording ? .red : .accentColor)
            }

            if project.audios.isEmpty {
                Text("Adicione uma música de fundo ou grave a sua voz. O áudio começa no ponto que você escolher.")
                    .foregroundStyle(.secondary)
            }
            ForEach(project.audios) { item in
                audioRow(project, item)
            }
        }
    }

    private func audioRow(_ project: Project, _ item: AudioItem) -> some View {
        let pid = project.id
        let aid = item.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: item.kind == .music ? "music.note" : "mic.fill")
                Text(item.name).lineLimit(1)
                Spacer()
                Text(timeString(item.sourceDuration)).font(.caption).foregroundStyle(.secondary)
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
            labeled("Limpeza de ruído") {
                CleanPicker(level: item.cleanLevel ?? 0) { v in
                    store.mutateAudio(pid, aid) { $0.cleanLevel = v }
                }
            }
            if item.kind == .music {
                Toggle("Abaixar quando houver voz", isOn: Binding(
                    get: { item.shouldDuck },
                    set: { v in store.mutateAudio(pid, aid) { $0.duck = v } }
                ))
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
        }
        .padding(14)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    private func toggleRecording(_ project: Project) async {
        if recorder.isRecording {
            guard let url = recorder.stop() else { return }
            if let item = await MediaImport.audioItem(from: url, kind: .voice, name: "Voz \(project.audios.filter { $0.kind == .voice }.count + 1)") {
                store.mutate(project.id) { $0.audios.append(item) }
            }
            try? FileManager.default.removeItem(at: url)
        } else {
            preview.player.pause()
            if await recorder.start() == false { micDenied = true }
        }
    }

    // MARK: Aba Exportar

    @ViewBuilder
    private func exportTab(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Formato", selection: $exportFormat) {
                ForEach(ExportFormat.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Qualidade", selection: $exportQuality) {
                ForEach(ExportQuality.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("MP4 \(Int(exportFormat.size.width))×\(Int(exportFormat.size.height)). Vertical para Reels, Shorts e TikTok; quadrado e horizontal para Facebook, YouTube e telas.")
                .foregroundStyle(.secondary)
            Text("Duração total: \(timeString(project.totalDuration))")

            Button {
                Task { await runExport(project) }
            } label: {
                Label(exporting ? "Exportando…" : "Exportar vídeo", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .disabled(exporting || project.clips.isEmpty)

            if exporting {
                ProgressView(value: Double(exportProgress))
            }
            if let exportError {
                Text(exportError).foregroundStyle(.red)
            }
            if let url = exportedURL {
                HStack(spacing: 12) {
                    ShareLink(item: url) {
                        Label("Compartilhar", systemImage: "square.and.arrow.up.on.square")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        Task { savedToPhotos = await Compositor.saveToPhotos(url) }
                    } label: {
                        Label("Salvar nas Fotos", systemImage: "photo.badge.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
                if savedToPhotos {
                    Label("Salvo nas Fotos", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        }
    }

    private func runExport(_ project: Project) async {
        preview.player.pause()
        exporting = true
        exportProgress = 0
        exportError = nil
        exportedURL = nil
        savedToPhotos = false
        defer { exporting = false }
        do {
            exportedURL = try await Compositor.export(project, format: exportFormat, quality: exportQuality) { exportProgress = $0 }
        } catch {
            exportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: Importação

    private func importPicked(_ items: [PhotosPickerItem]) async {
        importing = true
        defer {
            importing = false
            photoItems = []
        }
        for item in items {
            var clip: Clip?
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                    clip = await MediaImport.clip(forVideo: movie.fileName)
                }
            } else if let data = try? await item.loadTransferable(type: Data.self) {
                clip = await MediaImport.clip(forPhotoData: data)
            }
            if let clip {
                store.mutate(projectID) { $0.clips.append(clip) }
                selectedID = clip.id
            }
        }
    }

    private func addMovie(from url: URL) async {
        importing = true
        defer { importing = false }
        guard let file = Media.copyIn(url) else { return }
        if let clip = await MediaImport.clip(forVideo: file) {
            store.mutate(projectID) { $0.clips.append(clip) }
            selectedID = clip.id
        }
    }

    private func importMusic(_ urls: [URL]) async {
        for url in urls {
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            let name = url.deletingPathExtension().lastPathComponent
            if let item = await MediaImport.audioItem(from: url, kind: .music, name: name) {
                store.mutate(projectID) { $0.audios.append(item) }
            }
        }
    }

    // MARK: Util

    private func timeString(_ s: Double) -> String {
        let t = Int(max(0, s).rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}
