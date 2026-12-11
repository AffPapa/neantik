import Foundation

/// Semantic process-state tone shared by every profile surface.
///
/// Manual-close and recovery states are deliberately not presented as healthy
/// just because a process exists: they require the user's attention.
enum BrowserProcessStatusTone: Equatable, Sendable {
    case neutral
    case activity
    case healthy
    case attention
}

extension BrowserProfileProcessState {
    var statusTone: BrowserProcessStatusTone {
        switch self {
        case .stopped:
            .neutral
        case .checking, .closing:
            .activity
        case .managed, .externalVerified:
            .healthy
        case .externalManualOnly, .externalUnverified, .recoveryRequired:
            .attention
        }
    }
}

/// The user-facing availability of the embedded browser engine.
///
/// This deliberately distinguishes a completed lookup with no engine from a
/// lookup that is still running. A Boolean loading flag cannot represent the
/// missing and invalid states needed to explain a disabled launch action.
enum BrowserRuntimeAvailability: Equatable, Sendable {
    case resolving
    case ready
    case missing
    case invalid(message: String)
}

enum LiteWebKitProxyAvailability {
    static let blockedReason = "Прокси в WebKit Lite пока недоступен. Настройки сохранены, прямое подключение не выполняется."

    /// Availability displayed by Lite. Launch still revalidates the host and network
    /// process for each session. A system-store profile must never be upgraded in place.
    static let qualifiedLiteHostAvailable: Bool = {
        #if NEANTIK_WEBKIT_PROXY_PRODUCTION
        guard Bundle.main.bundleIdentifier == WebKitHostCodeIdentity.liteManagerIdentifier,
              Bundle.main.object(forInfoDictionaryKey: "NeAntikEngineScope") as? String == WebKitHostCodeIdentity.liteEngineScope,
              (try? WebKitHostCodeIdentity.qaSessionTransport(for: Bundle.main.bundleURL.appendingPathComponent(WebKitHostCodeIdentity.hostExecutableRelativePath))) == .detachedPresenter
        else { return false }
        #endif
        #if NEANTIK_WEBKIT_PROXY_QUALIFICATION || NEANTIK_WEBKIT_PROXY_PRODUCTION
        guard NeAntikApplicationEnvironment.runsWithoutBundledChromium,
              WebKitProxyFeature.launchEnabled,
              let pin = try? WebKitHostCodeIdentity.pinnedRuntime(in: Bundle.main.bundleURL)
        else { return false }
        return pin.supports(ProcessInfo.processInfo.operatingSystemVersion)
        #else
        return false
        #endif
    }()

    static var editorProxyAvailable: Bool {
        NeAntikApplicationEnvironment.runsWithoutBundledChromium
            ? qualifiedLiteHostAvailable : WebKitProxyFeature.launchEnabled
    }

    static func blocks(engine: BrowserEngine, hasProxy: Bool, isLite: Bool,
                       ownedHostAvailable: Bool = qualifiedLiteHostAvailable) -> Bool {
        isLite && engine == .webkit && hasProxy && !ownedHostAvailable
    }

    static func blocks(_ profile: BrowserProfile, isLite: Bool,
                       ownedHostAvailable: Bool = qualifiedLiteHostAvailable) -> Bool {
        blocks(engine: profile.engine, hasProxy: profile.proxy != nil, isLite: isLite,
               ownedHostAvailable: ownedHostAvailable && profile.webKitRuntimeGeneration == .isolatedV1)
    }
}

/// A UI-independent description of the profile's primary launch action.
///
/// Keeping this decision outside individual SwiftUI surfaces prevents the
/// toolbar, profile rows, menus, and detail view from presenting conflicting
/// actions for the same process state.
struct BrowserLaunchActionPresentation: Equatable, Sendable {
    let title: String
    let systemImage: String
    let isEnabled: Bool
    let help: String

    static func resolve(
        processState: BrowserProfileProcessState,
        isArchived: Bool,
        runtimeAvailability: BrowserRuntimeAvailability,
        routeBlockReason: String? = nil,
        isProxyTesting: Bool = false,
        isLaunchPreparation: Bool = false,
        isManagerPreparing: Bool = false
    ) -> Self {
        switch processState {
        case .closing:
            return Self(title: "Закрывается…", systemImage: "hourglass", isEnabled: false,
                        help: processState.guidance ?? "Завершается браузер и прокси")
        case .managed, .externalVerified:
            // A known running process always keeps its safe stop action. In
            // particular, an unrelated runtime lookup must not strand it.
            return Self(
                title: "Остановить",
                systemImage: "stop.fill",
                isEnabled: true,
                help: processState.guidance ?? "Остановить профиль"
            )

        case .checking:
            if isLaunchPreparation {
                return Self(
                    title: "Отменить подготовку",
                    systemImage: "xmark.circle.fill",
                    isEnabled: true,
                    help: "Отменить проверку прокси и запуск профиля"
                )
            }
            return Self(
                title: "Подготовка…",
                systemImage: "hourglass",
                isEnabled: false,
                help: processState.guidance ??
                    "NeAntik подготавливает данные профиля"
            )

        case .recoveryRequired:
            return Self(
                title: "Требуется проверка",
                systemImage: "exclamationmark.triangle.fill",
                isEnabled: false,
                help: processState.guidance ?? "Профиль временно заблокирован для защиты данных"
            )

        case .externalManualOnly, .externalUnverified:
            return Self(
                title: "Закрыть вручную",
                systemImage: "hand.raised.fill",
                isEnabled: false,
                help: processState.guidance ??
                    "Закрой окно браузера вручную"
            )

        case .stopped:
            if isArchived {
                return Self(
                    title: "В архиве",
                    systemImage: "archivebox",
                    isEnabled: false,
                    help: "Верни профиль из архива, чтобы запустить"
                )
            }

            if let routeBlockReason {
                return Self(title: "Запуск заблокирован", systemImage: "lock.fill",
                            isEnabled: false, help: routeBlockReason)
            }

            if isProxyTesting {
                return Self(
                    title: "Проверка прокси…",
                    systemImage: "hourglass",
                    isEnabled: false,
                    help: "Проверка прокси уже выполняется"
                )
            }

            if isManagerPreparing {
                return Self(
                    title: "Подготовка запуска…",
                    systemImage: "hourglass",
                    isEnabled: false,
                    help: "Сейчас подготавливается запуск профиля. " +
                        "Дождись результата; повторно нажимать не нужно."
                )
            }

            switch runtimeAvailability {
            case .resolving:
                return Self(
                    title: "Проверка…",
                    systemImage: "hourglass",
                    isEnabled: false,
                    help: "NeAntik проверяет браузерный движок. " +
                        "Запуск станет доступен после проверки."
                )

            case .ready:
                return Self(
                    title: "Запустить",
                    systemImage: "play.fill",
                    isEnabled: true,
                    help: "Запустить профиль"
                )

            case .missing:
                return Self(
                    title: "Запустить",
                    systemImage: "play.fill",
                    isEnabled: false,
                    help: "Встроенный браузерный движок не найден. " +
                        "Переустанови NeAntik из официального DMG или ZIP."
                )

            case let .invalid(message):
                let detail = message.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                return Self(
                    title: "Запустить",
                    systemImage: "play.fill",
                    isEnabled: false,
                    help: detail.isEmpty
                        ? "Браузерный движок не готов. Переустанови " +
                            "NeAntik из официального DMG или ZIP."
                        : "Браузерный движок не готов: \(detail)"
                )
            }
        }
    }

}
