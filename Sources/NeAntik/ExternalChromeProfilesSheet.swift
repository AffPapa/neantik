import SwiftUI

struct ExternalChromeProfilesSheet: View {
    @ObservedObject var controller: ExternalChromeProfiles
    let paths: AppPaths

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Профили внешнего Chrome").font(.title2.bold())
            Text("Окно откроется в установленном Chrome, с отдельной папкой данных. Маршрут определяет Chrome. Прокси и настройки приватности NeAntik здесь не применяются.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Имя внешнего профиля", text: $name)
                    .onSubmit(addProfile)
                Button("Добавить профиль", action: addProfile)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if controller.profiles.isEmpty {
                ContentUnavailableView("Нет внешних профилей", systemImage: "globe")
                    .frame(maxHeight: .infinity)
            } else {
                List(controller.profiles) { profile in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).fontWeight(.medium)
                            HStack {
                                Text("Создан:")
                                Text(profile.createdAt, format: .dateTime.day().month().year())
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            if let date = profile.lastProcessStart {
                                Text("Последний запуск процесса:")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(date, format: .dateTime.day().month().year().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let version = profile.lastChromeVersion {
                                Text("Chrome \(version)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        switch controller.states[profile.id] {
                        case .starting:
                            ProgressView().controlSize(.small)
                            Text("Запускается…")
                        case .running:
                            Button("Закрыть профиль Chrome") { controller.close(profile.id) }
                        case .stopping:
                            ProgressView().controlSize(.small)
                            Text("Закрывается…")
                        case .unconfirmed:
                            Button("Требует проверки в Chrome") { controller.recheck(profile.id, paths: paths) }
                        case nil:
                            Button("Открыть в Chrome") { controller.open(profile.id, paths: paths) }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(minWidth: 570, minHeight: 350)
        .onAppear { controller.reload(paths: paths) }
        .alert("Внешний Chrome", isPresented: Binding(
            get: { controller.error != nil },
            set: { if !$0 { controller.error = nil } }
        )) {
            Button("OK") { controller.error = nil }
        } message: {
            Text(controller.error ?? "")
        }
    }

    private func addProfile() {
        if controller.create(name: name, paths: paths) { name = "" }
    }
}
