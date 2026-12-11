#if DEBUG && NEANTIK_WEBKIT_PROXY_QUALIFICATION
import AppKit
import Darwin
import Foundation

/// Local driver for the same persistent profile store, credential backend and
/// launcher used by the editor. Only the signed disposable Dev fixture can run it.
@MainActor
enum LiteProfileRouteQualification {
    static func run() async throws {
        let environment = NeAntikApplicationEnvironment.resolve(bundleIdentifier: Bundle.main.bundleIdentifier)
        guard environment.isDevelopment, NeAntikApplicationEnvironment.runsWithoutBundledChromium,
              let root = Bundle.main.object(forInfoDictionaryKey: "NeAntikDevelopmentFixtureRoot") as? String,
              root.range(of: #"^/private/tmp/neantik-dev-fixture\.[A-Za-z0-9]+$"#, options: .regularExpression) != nil,
              let config = Bundle.main.object(forInfoDictionaryKey: "NeAntikLiteRouteFixture") as? [String: Int],
              let port = config["proxyPort"], (1024...65535).contains(port),
              let httpsPort = config["httpsPort"], (1024...65535).contains(httpsPort)
        else { throw NeAntikError.invalidProfile }
        let paths = AppPaths(rootDirectory: URL(fileURLWithPath: root, isDirectory: true))
        try paths.validatePrivateDirectory(paths.rootDirectory)
        guard KeychainStore.usesDisposableDevelopmentBackend(environment: environment, paths: paths, fixtureRoot: root),
              LiteWebKitProxyAvailability.qualifiedLiteHostAvailable,
              let password = readLine(), UUID(uuidString: password) != nil
        else { throw NeAntikError.invalidProxy }
        let keychain = KeychainStore.applicationStore(environment: environment, paths: paths)
        let store = ProfileStore(paths: paths)
        guard store.profiles.isEmpty else { throw NeAntikError.invalidProfile }
        let profile = try store.upsert(BrowserProfile(name: "Lite route QA",
            startURL: "https://lite-route.neantik-dns.invalid:\(httpsPort)/", engine: .webkit,
            webKitRuntimeGeneration: .isolatedV1,
            proxy: ProxyConfiguration(kind: .http, host: "127.0.0.1", port: port, username: "qa")))
        try keychain.saveProxyPassword(password, profileID: profile.id)
        defer { try? keychain.deleteProxyPassword(profileID: profile.id) }
        let manager = BrowserProcessManager(paths: paths, keychain: keychain)
        try await manager.launchWebKitProfileAsync(profile)
        try await Task.sleep(for: .seconds(18))
        manager.stop(profileID: profile.id)
        let deadline = ContinuousClock.now + .seconds(15)
        while manager.processState(for: profile.id) != .stopped && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard manager.processState(for: profile.id) == .stopped else { throw NeAntikError.invalidProfile }
    }
}
#endif
