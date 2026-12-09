import Foundation
import Observation

/// Guarda todos os projetos em Documents/projects.json
@MainActor @Observable
final class ProjectStore {
    static let shared = ProjectStore()

    var projects: [Project] = []

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private let fileURL = URL.documentsDirectory.appending(path: "projects.json")

    private init() {
        load()
    }

    func project(_ id: UUID) -> Project? {
        projects.first { $0.id == id }
    }

    @discardableResult
    func add(named name: String, kind: ProjectKind = .video) -> UUID {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var p = Project(name: clean.isEmpty ? (kind == .audio ? "Novo áudio" : "Novo vídeo") : clean)
        p.kind = kind
        projects.append(p)
        scheduleSave()
        return p.id
    }

    func rename(_ id: UUID, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        mutate(id) { $0.name = clean }
    }

    func delete(_ id: UUID) {
        guard let p = project(id) else { return }
        for c in p.clips {
            Grading.purge(file: c.file)
            Cleaner.purge(file: c.file)
            Media.remove(c.file)
            Media.remove(c.posterFile)
        }
        for a in p.audios {
            Cleaner.purge(file: a.file)
            Media.remove(a.file)
        }
        for f in Set(p.tracks.map { $0.file }) {
            Cleaner.purge(file: f)
            Media.remove(f)
        }
        projects.removeAll { $0.id == id }
        scheduleSave()
    }

    func mutate(_ id: UUID, _ change: (inout Project) -> Void) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        change(&projects[i])
        projects[i].updated = Date()
        scheduleSave()
    }

    func mutateClip(_ pid: UUID, _ cid: UUID, _ change: (inout Clip) -> Void) {
        mutate(pid) { p in
            guard let j = p.clips.firstIndex(where: { $0.id == cid }) else { return }
            change(&p.clips[j])
        }
    }

    func mutateAudioClip(_ pid: UUID, _ cid: UUID, _ change: (inout AudioClip) -> Void) {
        mutate(pid) { p in
            var list = p.audioClips ?? []
            guard let j = list.firstIndex(where: { $0.id == cid }) else { return }
            change(&list[j])
            p.audioClips = list
        }
    }

    func mutateAudio(_ pid: UUID, _ aid: UUID, _ change: (inout AudioItem) -> Void) {
        mutate(pid) { p in
            guard let j = p.audios.firstIndex(where: { $0.id == aid }) else { return }
            change(&p.audios[j])
        }
    }

    // MARK: Persistência

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        do {
            let data = try JSONEncoder().encode(projects)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Erro ao salvar: \(error)")
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode([Project].self, from: data) else { return }
        projects = saved
    }
}
