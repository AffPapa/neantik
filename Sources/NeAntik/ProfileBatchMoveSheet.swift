import SwiftUI

struct ProfileBatchMoveRequest: Identifiable {
    struct ProfileChoice: Identifiable {
        let id: UUID
        let name: String
        let detail: String?
    }

    let id = UUID()
    let profiles: [ProfileChoice]
    let folders: [ProfileFolder]
    let organizationRevision: UUID?

    init(profiles: [BrowserProfile], organization: ProfileOrganizationState) {
        func nameKey(_ profile: BrowserProfile) -> String {
            profile.name.folding(options: .caseInsensitive, locale: .current)
        }
        let sameNames = Dictionary(grouping: profiles, by: nameKey)
        self.profiles = profiles.map { profile in
            let detail: String?
            if sameNames[nameKey(profile), default: []].count > 1 {
                let folder = organization.folder(withID: organization.folderID(forProfileID: profile.id))?.name
                    ?? NSLocalizedString("Без папки", comment: "Batch profile folder")
                let engine = NSLocalizedString(profile.engine.title, comment: "Profile engine")
                detail = [folder, engine, profile.id.uuidString].joined(separator: " · ")
            } else {
                detail = nil
            }
            return ProfileChoice(id: profile.id, name: profile.name, detail: detail)
        }
        folders = organization.folders.sorted(by: ProfileFolder.areInIncreasingOrder)
        organizationRevision = organization.mutationRevision
    }
}

struct ProfileBatchMoveSheet: View {
    private enum Destination: Hashable {
        case unfiled
        case folder(UUID)

        var folderID: UUID? {
            if case .folder(let id) = self { return id }
            return nil
        }
    }

    let request: ProfileBatchMoveRequest
    let onMove: ([UUID], UUID?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var destination: Destination?
    @State private var errorMessage: String?
    @State private var stale = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Переместить профили").font(.title2.bold())
            Text(verbatim: String(format: NSLocalizedString("Выбрано %lld", comment: "Batch selection count"),
                                  Int64(selection.count)))
                .foregroundStyle(.secondary)
            List(request.profiles) { profile in
                Toggle(isOn: Binding(
                    get: { selection.contains(profile.id) },
                    set: { selected in
                        if selected { selection.insert(profile.id) }
                        else { selection.remove(profile.id) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                        if let detail = profile.detail {
                            Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            Picker("Папка назначения", selection: $destination) {
                Text("Выбери папку").tag(nil as Destination?)
                Text("Без папки").tag(Destination.unfiled as Destination?)
                ForEach(request.folders) { folder in
                    Text(folder.name).tag(Destination.folder(folder.id) as Destination?)
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Переместить", action: move)
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty || destination == nil || stale)
            }
        }
        .padding()
        .frame(minWidth: 450, minHeight: 340)
    }

    private func move() {
        guard let destination, !selection.isEmpty, !stale else { return }
        do {
            try onMove(request.profiles.map(\.id).filter { selection.contains($0) }, destination.folderID)
            dismiss()
        } catch {
            stale = error is ProfileMetadataUndoConflict || error is BrowserProfileDeletedError
                || (error as? ProfileOrganizationError) == .profileNotFound
            errorMessage = stale
                ? NSLocalizedString("Список профилей или папок изменился. Открой перенос заново.", comment: "Batch folder conflict")
                : error.localizedDescription
        }
    }
}
