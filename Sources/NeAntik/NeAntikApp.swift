import Darwin
import AppKit
import Foundation
import SwiftUI

@main
enum NeAntikEntryPoint {
    @MainActor
    static func main() {
        // The pinned helper must enter AppKit before SwiftUI constructs the
        // manager's delegate and property wrappers. Keep this in the app file
        // so the standalone RuntimeAuditCLI still excludes the entry point.
        if case .webKitHostChild = NeAntikLaunchIntent.parse(
            arguments: CommandLine.arguments).mode {
            WebKitHostChildRuntime.runAndExit()
        }
        #if DEBUG && NEANTIK_WEBKIT_PROXY_QUALIFICATION
        if CommandLine.arguments.dropFirst() == ["--lite-profile-route-qa"] {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                do {
                    try await LiteProfileRouteQualification.run()
                    Darwin.exit(EXIT_SUCCESS)
                } catch {
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                    Darwin.exit(EXIT_FAILURE)
                }
            }
            app.run()
            return
        }
        #endif
        NeAntikApp.main()
    }
}

struct NeAntikApp: App {
    @NSApplicationDelegateAdaptor(NeAntikApplicationDelegate.self) private var applicationDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var helpNavigation = HelpNavigation()
    @StateObject private var updateController: ApplicationUpdateController
    @StateObject private var store: ProfileStore
    @StateObject private var processes: BrowserProcessManager
    @StateObject private var mcpGUI: MCPGUIControlCoordinator
    @StateObject private var telemetry: TelemetryController
    @StateObject private var fingerprintObservationStore:
        FingerprintObservationStore
    @StateObject private var proxyHealthCoordinator:
        ProxyHealthCoordinator

    private let updateAuditIsolation: DirectUpdateAuditIsolation?
    private let keychain: KeychainStore
    private let backupComposition: BackupApplicationComposition
    private let credentialCleanup: DeletedProfileCredentialCleanup
    private let runtimeLocator = BrowserRuntimeLocator()
    private let launchIntent: NeAntikLaunchIntent
    private let fingerprintEvidenceReleaseContext:
        FingerprintEvidenceReleaseContext?

    private var uiSmokeColorScheme: ColorScheme? {
        switch ProcessInfo.processInfo.environment[
            "NEANTIK_UI_SMOKE_COLOR_SCHEME"
        ]?.lowercased() {
        case "dark": .dark
        case "light": .light
        default: nil
        }
    }

    init() {
        let launchIntent = NeAntikLaunchIntent.parse(
            arguments: CommandLine.arguments
        )
        let updateAuditIsolation = DirectUpdateCandidateBootstrap.runIfRequested()
        self.updateAuditIsolation = updateAuditIsolation
        do { try ApplicationInstallLifecycle.enter() }
        catch {
            #if DEBUG
            DirectUpdateCandidateBootstrap.recordQualificationRefusal("ordinary-lifecycle")
            #endif
            if CommandLine.arguments.count == 1 {
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Запуск NeAntik временно недоступен", comment: "Launch unavailable alert")
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: NSLocalizedString("Закрыть", comment: "Close alert"))
                NSApplication.shared.setActivationPolicy(.regular)
                NSApplication.shared.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            Self.writeControlErrorAndExit(error.localizedDescription + "\n", code: EX_TEMPFAIL)
        }
        #if DEBUG
        if CommandLine.arguments.count == 2,
           CommandLine.arguments[1] == BackupScopeQualification.argument {
            BackupScopeQualification.runAndExit()
        }
        if CommandLine.arguments.count == 2,
           CommandLine.arguments[1] == ProxyRelayOwnerQualification.argument {
            ProxyRelayOwnerQualification.runAndExit()
        }
        #endif
        switch launchIntent.mode {
        case .proxyRelayOwner:
            ProxyRelayOwner.runAndExit()
        case .webKitHostChild:
            // Defensive only: normal helper entry bypasses SwiftUI entirely.
            WebKitHostChildRuntime.runAndExit()
        case let .mcpStdio(dataRoot):
            MCPStdioServer.runAndExit(dataRoot: dataRoot)
        case let .mcpManagement(dataRoot):
            MCPStdioServer.runAndExit(dataRoot: dataRoot, allowsManagement: true)
        case let .mcpLoopbackQA(dataRoot, proxyPort):
            MCPStdioServer.runAndExit(dataRoot: dataRoot, allowsManagement: true,
                                      loopbackQAProxyPort: proxyPort)
        case let .fingerprintEnrollment(outputURL):
            Self.runFingerprintEnrollmentAndExit(outputURL: outputURL)
        case let .fingerprintRetirement(request):
            do {
                try FingerprintEvidenceRetirement.run(request)
                Darwin.exit(EXIT_SUCCESS)
            } catch {
                Self.writeControlErrorAndExit(
                    "Не удалось подтвердить удаление временного ключа аудита: " +
                        error.localizedDescription + "\n", code: EX_DATAERR)
            }
        case .invalidControlArguments:
            Self.writeControlErrorAndExit(
                "Неверные параметры защищённого режима NeAntik.\n",
                code: EX_USAGE
            )
        case let .interactive(request, _):
            self.launchIntent = launchIntent
            if let request {
                do {
                    let executableURL = URL(
                        fileURLWithPath: CommandLine.arguments[0]
                    )
                    guard let bundleURL =
                            NeAntikLaunchIntent.applicationBundleURL(
                                forExecutablePath:
                                    CommandLine.arguments[0]
                            ),
                          let releaseBundle = Bundle(url: bundleURL)
                    else {
                        throw FingerprintEvidenceReleaseError
                            .candidateMetadataMismatch
                    }
                    switch try FingerprintEvidenceReleaseContext.load(
                            request: request,
                            executableURL: executableURL,
                            bundle: releaseBundle,
                            recoverExistingEvidence:
                                launchIntent.recoversExistingFingerprintEvidence
                        ) {
                    case let .audit(context):
                        if launchIntent.requiresUpdateAuditAuthority {
                            // A parsed manifest alone cannot grant a GUI that
                            // avoids the automatic fingerprint signing path.
                            try context.authenticateUpdateAuditIsolation()
                        }
                        fingerprintEvidenceReleaseContext = context
                    case .recovered:
                        Darwin.exit(EXIT_SUCCESS)
                    }
                } catch {
                    Self.writeControlErrorAndExit(
                        "Не удалось подготовить защищённую проверку выпуска: " +
                            error.localizedDescription + "\n",
                        code: EX_DATAERR
                    )
                }
            } else {
                fingerprintEvidenceReleaseContext = nil
            }
        }

        let environment = NeAntikApplicationEnvironment.resolve(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            environment: ProcessInfo.processInfo.environment
        )
        let auditRoot = updateAuditIsolation?.root ?? fingerprintEvidenceReleaseContext?.request.managerDataRoot
        do { try updateAuditIsolation?.validate() }
        catch { Self.writeControlErrorAndExit("Не удалось подтвердить изоляцию проверки обновления.\n", code: EX_NOPERM) }
        let backupQualification: BackupGUIQualificationContext?
        do {
            backupQualification = auditRoot == nil ? try BackupGUIQualificationContext.resolve(
                bundleIdentifier: Bundle.main.bundleIdentifier,
                runID: Bundle.main.object(forInfoDictionaryKey: BackupGUIQualificationContext.runIDKey) as? String,
                root: Bundle.main.object(forInfoDictionaryKey: BackupGUIQualificationContext.rootKey) as? String
            ) : nil
        } catch {
            #if DEBUG
            DirectUpdateCandidateBootstrap.recordQualificationRefusal("ordinary-backup-qualification")
            #endif
            Self.writeControlErrorAndExit("Не удалось подтвердить изолированный стенд копий данных.\n", code: EX_NOPERM)
        }
        let paths: AppPaths
        if let auditRoot {
            paths = AppPaths(rootDirectory: auditRoot)
        } else if let backupQualification {
            paths = AppPaths(rootDirectory: backupQualification.root)
        } else if environment.isDevelopment || environment.isLite || environment.isProductionDiagnostic {
            paths = AppPaths(rootDirectory: environment.applicationSupportRoot())
        } else {
            paths = AppPaths()
        }
        do {
            backupComposition = try BackupApplicationComposition.resolve(
                environment: environment, paths: paths, validatedReleaseAudit: auditRoot != nil,
                qualification: backupQualification
            )
        } catch {
            #if DEBUG
            DirectUpdateCandidateBootstrap.recordQualificationRefusal("ordinary-backup-composition")
            #endif
            Self.writeControlErrorAndExit("Не удалось подтвердить доступ к копиям данных.\n", code: EX_NOPERM)
        }
        let keychain = auditRoot == nil
            ? KeychainStore.applicationStore(environment: environment, paths: paths)
            : KeychainStore(backend: ReleaseAuditKeychainBackend(), service: "app.neantik.release-audit.proxy", legacyService: nil)
        self.keychain = keychain
        credentialCleanup = DeletedProfileCredentialCleanup(
            paths: paths,
            keychain: keychain
        )
        let makeUpdateClient: () -> any ApplicationUpdateTransport
        if let updateAuditIsolation {
            makeUpdateClient = { DirectUpdateOwnerClient(auditIsolation: updateAuditIsolation) }
        } else if let context = fingerprintEvidenceReleaseContext {
            // Disk custody is captured on the client's utility worker after the
            // app has created its synthetic store. No signer authority crosses.
            let root = context.request.managerDataRoot, manifest = context.candidateManifest
            makeUpdateClient = { DirectUpdateOwnerClient(prepareAuditIsolation: {
                try DirectUpdateAuditIsolation.capture(root: root, validatedManifest: manifest)
            }) }
        } else { makeUpdateClient = { DirectUpdateOwnerClient() } }
        _updateController = StateObject(wrappedValue: ApplicationUpdateController(makeClient: makeUpdateClient))
        let browserIsolation: ReleaseAuditBrowserIsolation?
        do {
            if let updateAuditIsolation {
                browserIsolation = try .authenticatedContinuation(updateAuditIsolation)
            } else if let context = fingerprintEvidenceReleaseContext {
                browserIsolation = try .authenticatedRelease(context)
            } else { browserIsolation = nil }
        } catch {
            Self.writeControlErrorAndExit("Не удалось подтвердить временное хранилище браузера для проверки выпуска.\n", code: EX_NOPERM)
        }
        let profileStore = ProfileStore(paths: paths)
        let processManager = BrowserProcessManager(paths: paths, releaseAuditBrowserIsolation: browserIsolation,
            keychain: keychain)
        _store = StateObject(wrappedValue: profileStore)
        _processes = StateObject(wrappedValue: processManager)
        let guiControl = MCPGUIControlCoordinator(store: profileStore, processes: processManager)
        _mcpGUI = StateObject(wrappedValue: guiControl)
        // Help can be restored without a main window. Quit must still drain
        // the same GUI-owned windows and control endpoint.
        NeAntikApplicationDelegate.processes = processManager
        NeAntikApplicationDelegate.mcpGUI = guiControl
        _telemetry = StateObject(
            wrappedValue: TelemetryController(edition: .direct)
        )
        _fingerprintObservationStore = StateObject(
            wrappedValue: FingerprintObservationStore()
        )
        _proxyHealthCoordinator = StateObject(
            wrappedValue: ProxyHealthCoordinator(
                fileURL: paths.proxyHealthFile
            )
        )
    }

    var body: some Scene {
        Window("NeAntik", id: "main") {
            ContentView(
                store: store,
                processes: processes,
                updateController: updateController,
                telemetry: telemetry,
                fingerprintObservationStore: fingerprintObservationStore,
                proxyHealthCoordinator: proxyHealthCoordinator,
                keychain: keychain,
                backupComposition: backupComposition,
                credentialCleanup: credentialCleanup,
                runtimeLocator: runtimeLocator,
                launchIntent: launchIntent,
                fingerprintEvidenceReleaseContext:
                    fingerprintEvidenceReleaseContext
            )
            .environmentObject(helpNavigation)
            .preferredColorScheme(uiSmokeColorScheme)
            .background {
                WindowMinimumSizeEnforcer(
                    minimumContentSize: CGSize(
                        width: WorkspaceLayout.minimumWindowWidth,
                        height: WorkspaceLayout.minimumWindowHeight
                    )
                )
                .frame(width: 0, height: 0)
            }
            .onAppear {
                NativeMenuLocalization.applyAfterMenuCreation()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.didBecomeActiveNotification
                )
            ) { _ in
                NativeMenuLocalization.applyAfterMenuCreation()
            }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentMinSize)
        .commands {
            WorkspaceCommandMenu()
            ProfileCommandMenu()
            NeAntikHelpCommands(navigation: helpNavigation)
        }
        // Audit entry is explicit: do not depend on macOS restoring a main
        // scene after a previous stdio-only or closed-window session.
        .onChange(of: launchIntent.opensAuditWindow, initial: true) {
            if launchIntent.opensAuditWindow {
                Task { @MainActor in
                    await Task.yield() // Let SwiftUI register the named scene.
                    openWindow(id: "main")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            }
        }

        Window("Справка NeAntik", id: "help") {
            NeAntikHelpWindow(
                navigation: helpNavigation,
                guiControl: mcpGUI,
                store: store,
                connection: MCPConnectionConfiguration(
                    executable: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]),
                    dataRoot: store.paths.rootDirectory
                )
            )
        }
        .defaultSize(width: 980, height: 720)
        .windowResizability(.contentMinSize)
    }

    private static func runFingerprintEnrollmentAndExit(
        outputURL: URL
    ) -> Never {
        do {
            try FingerprintEvidenceEnrollmentRunner().run(
                outputURL: outputURL
            )
            Darwin.exit(EXIT_SUCCESS)
        } catch {
            let detail = error.localizedDescription
            writeControlErrorAndExit(
                "Secure Enclave не подготовил данные проверки выпуска: " +
                    "\(detail)\n",
                code: EX_UNAVAILABLE
            )
        }
    }

    private static func writeControlErrorAndExit(
        _ message: String,
        code: Int32
    ) -> Never {
        if let data = message.data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
        Darwin.exit(code)
    }
}
