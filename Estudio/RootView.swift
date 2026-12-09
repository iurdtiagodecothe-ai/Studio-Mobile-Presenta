import SwiftUI

// MARK: - Biblioteca de vídeos

struct RootView: View {
    @Environment(ProjectStore.self) private var store

    @State private var path: [UUID] = []
    @State private var showNew = false
    @State private var newName = ""
    @State private var newKind: ProjectKind = .video
    @State private var showStudio = false
    @State private var renameID: UUID?
    @State private var renameText = ""
    @State private var deleteID: UUID?

    private let columns = [GridItem(.adaptive(minimum: 170), spacing: 20)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if store.projects.isEmpty {
                    ContentUnavailableView(
                        "Nenhum vídeo",
                        systemImage: "film.stack",
                        description: Text("Toque em + para criar o primeiro.")
                    )
                    .padding(.top, 80)
                }
                LazyVGrid(columns: columns, spacing: 24) {
                    ForEach(store.projects.sorted { $0.updated > $1.updated }) { p in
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
                .padding(24)
            }
            .navigationTitle("Estúdio")
            .toolbar {
                Menu {
                    Button("Novo vídeo", systemImage: "film") {
                        newName = ""
                        newKind = .video
                        showNew = true
                    }
                    Button("Novo áudio", systemImage: "waveform") {
                        newName = ""
                        newKind = .audio
                        showNew = true
                    }
                    Divider()
                    Button("Estúdio: gravar ou ao vivo", systemImage: "camera.aperture") {
                        showStudio = true
                    }
                } label: {
                    Label("Novo", systemImage: "plus")
                }
            }
            .fullScreenCover(isPresented: $showStudio) {
                StudioView(allowLive: true) { url in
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
