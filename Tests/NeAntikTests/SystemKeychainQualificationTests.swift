import Foundation
import Testing
@testable import NeAntik

struct SystemKeychainQualificationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NEANTIK_QA_SYSTEM_KEYCHAIN"] == "1"))
    func profilePasswordSurvivesReopenReplacementAndRemoval() throws {
        let paths = AppPaths(rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let environment = NeAntikApplicationEnvironment.resolve(bundleIdentifier: NeAntikApplicationEnvironment.liteBundleIdentifier)
        func reopen() -> KeychainStore {
            .applicationStore(environment: environment, paths: paths, fixtureRoot: nil)
        }
        let id = UUID()
        let initial = UUID().uuidString
        let replacement = UUID().uuidString
        let empty = try reopen().proxyPassword(profileID: id) == nil
        try #require(empty)
        defer { try? reopen().deleteProxyPassword(profileID: id) }
        try reopen().saveProxyPassword(initial, profileID: id)
        let initialMatches = try reopen().proxyPassword(profileID: id) == initial
        try #require(initialMatches)
        try reopen().updateProxyPasswordForProfileEdit(replacement, profileID: id)
        let replacementMatches = try reopen().proxyPassword(profileID: id) == replacement
        try #require(replacementMatches)
        try reopen().updateProxyPasswordForProfileEdit(nil, profileID: id)
        let removed = try reopen().proxyPassword(profileID: id) == nil
        #expect(removed)
    }
}
