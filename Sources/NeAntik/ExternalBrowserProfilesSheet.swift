import SwiftUI

struct ExternalBrowserProfilesSheet: View {
    @ObservedObject var controller: ExternalBrowserProfiles
    let paths: AppPaths

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var startURL = ""
    private var chrome: Bool { controller.browser == .chrome }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(LocalizedStringKey(chrome ? "Профили внешнего Chrome" : "Профили внешнего Firefox")).font(.title2.bold())
            Text("Окно откроется в установленном браузере с отдельной папкой данных. Маршрут определяет браузер. Прокси и настройки приватности NeAntik здесь не применяются.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if controller.installationMissing {
                Text(LocalizedStringKey(chrome
                    ? "Установи Google Chrome в папку «Программы»."
                    : "Установи Firefox в папку «Программы»."))
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Link(LocalizedStringKey(chrome ? "Скачать Chrome" : "Скачать Firefox"),
                         destination: controller.browser.downloadURL)
                    Button("Проверить снова", action: controller.refreshInstallation)
                }
            }
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Имя внешнего профиля", text: $name)
                        .accessibilityIdentifier("external-profile-name")
                        .onSubmit(addProfile)
                    TextField("Стартовая страница (необязательно)", text: $startURL)
                        .accessibilityIdentifier("external-profile-start-url")
                        .onSubmit(addProfile)
                }
                Button("Добавить профиль", action: addProfile)
                    .accessibilityIdentifier("external-profile-add")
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
                            if let startURL = profile.startURL {
                                Text(verbatim: startURL).lineLimit(1).truncationMode(.middle)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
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
                            if let version = profile.lastBrowserVersion {
                                Text(verbatim: "\(controller.browser.displayName) \(version)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        switch controller.states[profile.id] {
                        case .starting:
                            ProgressView().controlSize(.small)
                            Text("Запускается…")
                        case .running:
                            Button(LocalizedStringKey(chrome ? "Закрыть профиль Chrome" : "Закрыть профиль Firefox")) {
                                controller.close(profile.id)
                            }
                        case .stopping:
                            ProgressView().controlSize(.small)
                            Text("Закрывается…")
                        case .unconfirmed:
                            Button(LocalizedStringKey(chrome ? "Требует проверки в Chrome" : "Требует проверки в Firefox")) {
                                controller.recheck(profile.id, paths: paths)
                            }
                        case nil:
                            Button(LocalizedStringKey(chrome ? "Открыть в Chrome" : "Открыть в Firefox")) {
                                controller.open(profile.id, paths: paths)
                            }
                            .disabled(controller.installationMissing)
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
        .alert(Text(LocalizedStringKey(chrome ? "Внешний Chrome" : "Внешний Firefox")), isPresented: Binding(
            get: { controller.error != nil },
            set: { if !$0 { controller.error = nil } }
        )) {
            Button("OK") { controller.error = nil }
        } message: {
            Text(controller.error ?? "")
        }
    }

    private func addProfile() {
        if controller.create(name: name, startURL: startURL, paths: paths) {
            name = ""
            startURL = ""
        }
    }
}
