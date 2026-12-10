import SwiftUI

// MARK: - Biblioteca de vídeos

struct RootView: View {
    @Environment(ProjectStore.self) private var store

    @State private var path: [UUID] = []
    @State private var showNew = false
    @State private var newName = ""
    @State private var newKind: ProjectKind = .video
    @State private var studioMode: StudioMode?
    @State private var filter: LibraryFilter = .all
    @State private var renameID: UUID?
    @State private var renameText = ""
    @State private var deleteID: UUID?

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 18)]
    private let tileColumns = [GridItem(.adaptive(minimum: 230), spacing: 14)]

    enum LibraryFilter: String, CaseIterable, Identifiable {
        case all = "Todos", video = "Vídeos", audio = "Áudios"
        var id: String { rawValue }
    }

    private var shown: [Project] {
        store.projects
            .filter { p in
                switch filter {
                case .all: return true
                case .video: return !p.isAudio
                case .audio: return p.isAudio
                }
            }
            .sorted { $0.updated > $1.updated }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Apresenta", systemImage: "sparkles")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white.opacity(0.8))
            Text("Apresenta Estúdio")
                .font(.system(size: 38, weight: .heavy, design: .rounded))
            Text("Grave, transmita ao vivo e monte vídeos curtos em um só lugar.")
                .font(.body)
                .foregroundStyle(.white.opacity(0.85))
            HStack(spacing: 8) {
                statChip("\(store.projects.filter { !$0.isAudio }.count)", "vídeos", "film")
                statChip("\(store.projects.filter { $0.isAudio }.count)", "áudios", "waveform")
            }
            .padding(.top, 6)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
        .background(
            LinearGradient(
                colors: [Color(red: 0.16, green: 0.42, blue: 0.98), Color(red: 0.34, green: 0.24, blue: 0.82)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 26)
        )
        .overlay(alignment: .topTrailing) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 90, weight: .thin))
                .foregroundStyle(.white.opacity(0.18))
                .padding(20)
        }
    }

    private func statChip(_ number: String, _ label: String, _ icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text("\(number) \(label)").font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.white.opacity(0.2), in: Capsule())
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Começar").font(.title3.bold())
            LazyVGrid(columns: tileColumns, spacing: 14) {
                tile("Gravar", "Câmera própria com modos e predefinições", "record.circle.fill", .red) {
                    studioMode = .record
                }
                tile("Ao vivo", "YouTube e Facebook, com cena de duas câmeras", "dot.radiowaves.left.and.right", .orange) {
                    studioMode = .live
                }
                tile("Novo vídeo", "Monte clipes verticais com transições e legendas", "film.stack.fill", Color.accentColor) {
                    newName = ""; newKind = .video; showNew = true
                }
                tile("Novo áudio", "Grave, corte e limpe a voz", "waveform", .teal) {
                    newName = ""; newKind = .audio; showNew = true
                }
            }
        }
    }

    private func tile(_ title: String, _ subtitle: String, _ icon: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(color.gradient, in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.08)))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var projectsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Seus projetos").font(.title3.bold())
                Spacer()
                if !store.projects.isEmpty {
                    Picker("Filtro", selection: $filter) {
                        ForEach(LibraryFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)
                }
            }
            if shown.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.accentColor)
                    Text(store.projects.isEmpty ? "Seu primeiro projeto começa aqui" : "Nada nesta lista")
                        .font(.headline)
                    Text(store.projects.isEmpty
                         ? "Toque em Gravar para filmar agora, ou em Novo vídeo para montar com fotos e vídeos da galeria."
                         : "Escolha outro filtro ou crie um projeto novo.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(32)
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .strokeBorder(.white.opacity(0.18), style: StrokeStyle(lineWidth: 1.5, dash: [6, 6]))
                )
            } else {
                LazyVGrid(columns: columns, spacing: 22) {
                    ForEach(shown) { p in
                        NavigationLink(value: p.id) {
                            ProjectCard(project: p)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Renomear", systemImage: "pencil") {
                                renameText = p.name
                                renameID = p.id
                            }
                            Button("Excluir", systemImage: "trash", role: .destructive) {
                                deleteID = p.id
                            }
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    hero
                    quickActions
                    projectsSection
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            .background(
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.08, blue: 0.16), .black],
                    startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea()
            )
            .toolbar(.hidden, for: .navigationBar)
            .fullScreenCover(item: $studioMode) { m in
                StudioView(allowLive: true, initialMode: m) { url in
                    let id = store.add(named: "Gravação")
                    Task {
                        if let file = Media.copyIn(url), let clip = await MediaImport.clip(forVideo: file) {
                            store.mutate(id) { $0.clips.append(clip) }
                            path.append(id)
                        }
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if store.project(id)?.isAudio == true {
                    AudioEditorView(projectID: id)
                } else {
                    EditorView(projectID: id)
                }
            }
            .alert(newKind == .audio ? "Novo áudio" : "Novo vídeo", isPresented: $showNew) {
                TextField("Nome", text: $newName)
                Button("Criar") {
                    let id = store.add(named: newName, kind: newKind)
                    path.append(id)
                }
                Button("Cancelar", role: .cancel) {}
            }
            .alert(
                "Renomear",
                isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })
            ) {
                TextField("Nome", text: $renameText)
                Button("Salvar") {
                    if let id = renameID { store.rename(id, to: renameText) }
                    renameID = nil
                }
                Button("Cancelar", role: .cancel) { renameID = nil }
            }
            .alert(
                "Excluir vídeo?",
                isPresented: Binding(get: { deleteID != nil }, set: { if !$0 { deleteID = nil } })
            ) {
                Button("Excluir", role: .destructive) {
                    if let id = deleteID { store.delete(id) }
                    deleteID = nil
                }
                Button("Cancelar", role: .cancel) { deleteID = nil }
            } message: {
                Text("Os clipes e áudios deste projeto também serão apagados do app.")
            }
        }
    }
}

struct PosterView: View {
    let file: String?

    var body: some View {
        ZStack {
            Color.white.opacity(0.06)
            if let file, let img = UIImage(contentsOfFile: Media.url(file).path) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            }
        }
        .clipped()
    }
}

struct ProjectCard: View {
    let project: Project

    private var durationText: String {
        let t = Int(project.totalDuration.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if project.isAudio {
                    ZStack {
                        Color.white.opacity(0.06)
                        Image(systemName: "waveform")
                            .font(.system(size: 44))
                            .foregroundStyle(Color.accentColor)
                    }
                } else {
                    PosterView(file: project.clips.first?.posterFile)
                }
            }
                .aspectRatio(9 / 16, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.12)))
                .overlay(alignment: .bottomTrailing) {
                    Text(durationText)
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(8)
                }
                .overlay(alignment: .topLeading) {
                    Image(systemName: project.isAudio ? "waveform" : "film")
                        .font(.caption.weight(.bold))
                        .padding(7)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(8)
                }
            Text(project.name)
                .font(.headline)
                .lineLimit(1)
            Text(project.isAudio
                 ? "\(project.tracks.count) trechos · \(Int(project.totalDuration.rounded())) s"
                 : "\(project.clips.count) clipes · \(Int(project.totalDuration.rounded())) s")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
