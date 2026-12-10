import Foundation
import Testing
@testable import NeAntik

struct ExternalBrowserProfilesTests {
    @Test func profilesHaveSeparateDataAndPersistentDates() throws {
        try withStorage { storage in
            let first = try storage.create(name: " A ", now: Date(timeIntervalSince1970: 10))
            let second = try storage.create(name: "B", now: Date(timeIntervalSince1970: 20))
            #expect(first.name == "A")
            #expect(storage.browserData(first.id) != storage.browserData(second.id))
            #expect(storage.cache(first.id) != storage.cache(second.id))
            #expect(!FileManager.default.fileExists(atPath: storage.paths.profilesFile.path))
            try storage.recordVersionBeforeLaunch(first.id, version: "158.0.8127.91")
            #expect(try storage.read(first.id).lastProcessStart == nil)
            let opened = Date(timeIntervalSince1970: 40)
            try storage.recordStart(first.id, version: "158.0.8127.91", at: opened)
            let saved = try storage.list()
            #expect(saved.map(\.id) == [first.id, second.id])
            #expect(saved.first?.lastProcessStart == opened)
            #expect(saved.last?.lastProcessStart == nil)
        }
    }

    @Test func symlinkAndMetadataIdentityFailClosed() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let other = try storage.create(name: "B")
            let target = storage.browserData(other.id)
            let data = storage.browserData(profile.id)
            try FileManager.default.removeItem(at: data)
            try FileManager.default.createSymbolicLink(at: data, withDestinationURL: target)
            #expect(throws: ExternalBrowserError.self) { try storage.read(profile.id) }
            #expect(throws: ExternalBrowserError.self) {
                try storage.recordVersionBeforeLaunch(profile.id, version: "158.0.8127.91")
            }
            #expect(try storage.read(other.id).lastBrowserVersion == nil)
            let overwritten = storage.directory(other.id).appendingPathComponent("profile.json")
            try storage.paths.writePrivateFile(JSONEncoder().encode(profile), to: overwritten)
            #expect(throws: ExternalBrowserError.self) { try storage.read(other.id) }
        }
    }

    @Test func readsOnlyPrivateBoundedRegularMetadata() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "Fixture")
            let metadata = storage.directory(profile.id).appendingPathComponent("profile.json")
            let bytes = try Data(contentsOf: metadata)
            let moved = metadata.deletingLastPathComponent().appendingPathComponent("saved.json")

            try FileManager.default.moveItem(at: metadata, to: moved)
            try FileManager.default.createSymbolicLink(at: metadata, withDestinationURL: moved)
            #expect(throws: ExternalBrowserError.self) { try storage.read(profile.id) }
            try FileManager.default.removeItem(at: metadata)
            try FileManager.default.moveItem(at: moved, to: metadata)

            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: metadata.path)
            #expect(throws: ExternalBrowserError.self) { try storage.read(profile.id) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
            try Data(repeating: 0x20, count: 16_385).write(to: metadata)
            #expect(throws: ExternalBrowserError.self) { try storage.read(profile.id) }

            try bytes.write(to: metadata)
            #expect(try storage.read(profile.id) == profile)
        }
    }

    @Test func movedFirefoxDataKeepsProfilesVisibleAndCanBeRestored() throws {
        try withStorage { original in
            let storage = ExternalBrowserProfileStorage(paths: original.paths, browser: .firefox)
            let moved = try storage.create(name: "Moved", now: Date(timeIntervalSince1970: 10))
            let available = try storage.create(name: "Available", now: Date(timeIntervalSince1970: 20))
            let data = storage.browserData(moved.id)
            let backup = storage.directory(moved.id).appendingPathComponent("BrowserData-backup")
            try FileManager.default.moveItem(at: data, to: backup)

            #expect(try storage.list() == [moved, available])
            #expect(try storage.read(available.id) == available)
            do {
                _ = try storage.read(moved.id)
                Issue.record("A profile with missing data must not open")
            } catch ExternalBrowserError.missingProfileData {}
            #expect(!FileManager.default.fileExists(atPath: data.path))

            try FileManager.default.moveItem(at: backup, to: data)
            #expect(try storage.read(moved.id) == moved)
        }
    }

    @Test func browserDownloadAppearsOnlyForMissingBundle() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let bundle = storage.directory(profile.id).appendingPathComponent("Browser.app", isDirectory: true)
            #expect(ExternalBrowserInstallation.isMissing(at: bundle))
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
            #expect(!ExternalBrowserInstallation.isMissing(at: bundle))
            #expect(ExternalBrowserKind.firefox.downloadURL.host == "www.mozilla.org")
            #expect(ExternalBrowserKind.chrome.downloadURL.host == "www.google.com")
        }
    }

    @Test func dataFenceAndVersionComparison() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let data = storage.browserData(profile.id)
            let executable = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
            let chrome = ExternalBrowserInstallation(executable: executable, version: "158.0.8127.91")
            let args = ExternalBrowserInstallation.arguments(data: data, cache: storage.cache(profile.id))
            #expect(chrome.matchesProfile(
                BrowserProcessArguments(executablePath: executable.path, arguments: args), data: data
            ))
            let duplicate = BrowserProcessArguments(executablePath: executable.path,
                arguments: args + ["--user-data-dir", "/unrelated"])
            #expect(!chrome.matchesProfile(duplicate, data: data))
            #expect(try ExternalBrowserInstallation.singletonPID(in: data) == nil)
            try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("SingletonLock").path,
                                                       withDestinationPath: "test-host-1234")
            #expect(try ExternalBrowserInstallation.singletonPID(in: data) == 1234)
            #expect(!args.contains(where: { $0.hasPrefix("--proxy") || $0.hasPrefix("--remote-debugging") }))
            #expect(throws: ExternalBrowserError.self) { try chrome.requireNoDowngrade(from: "158.0.8127.107") }
            try chrome.requireNoDowngrade(from: "157.0.9999.900")
            #expect(throws: ExternalBrowserError.self) { try ExternalBrowserInstallation.versionParts("158.0.1") }
            #expect(throws: ExternalBrowserError.self) { try storage.create(name: "\n") }
        }
    }

    @Test func exitedOwnerCanReleaseBeforeOutstandingObserverIsDestroyed() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let directory = storage.directory(profile.id)
            let first = try storage.paths.acquireExternalBrowserGuard(in: directory)
            let waitingObserver = first
            #expect(throws: ProfileProcessBusyError.self) {
                try storage.paths.acquireExternalBrowserGuard(in: directory)
            }
            first.release()
            let next = try storage.paths.acquireExternalBrowserGuard(in: directory)
            withExtendedLifetime(waitingObserver) {
                next.release()
            }
        }
    }

    @Test func readsAndUpdatesLegacyChromeRecord() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let file = storage.directory(profile.id).appendingPathComponent("profile.json")
            let legacy: [String: Any] = [
                "id": profile.id.uuidString, "name": "Legacy", "createdAt": 10,
                "lastProcessStart": 20, "lastChromeVersion": "158.0.8127.91"
            ]
            try storage.paths.writePrivateFile(JSONSerialization.data(withJSONObject: legacy), to: file)
            let decoded = try storage.read(profile.id)
            #expect(decoded.name == "Legacy")
            #expect(decoded.lastBrowserVersion == "158.0.8127.91")
            #expect(decoded.launchPage == "about:blank")
            let date = Date(timeIntervalSince1970: 40)
            try storage.recordStart(profile.id, version: "158.0.8127.107", at: date)
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            #expect(saved["lastChromeVersion"] as? String == "158.0.8127.107")
            #expect(saved["lastBrowserVersion"] == nil)
            #expect(saved["startURL"] == nil)
            #expect(try storage.read(profile.id).lastProcessStart == date)
        }
    }

    @Test func startPageSurvivesLaunchMetadataUpdates() throws {
        try withStorage { chrome in
            let firefox = ExternalBrowserProfileStorage(paths: chrome.paths, browser: .firefox)
            for storage in [chrome, firefox] {
                let startURL = "http://127.0.0.1:49152/owned-fixture"
                let profile = try storage.create(name: "A", startURL: " \(startURL) ")
                try storage.recordVersionBeforeLaunch(profile.id, version: "161.0")
                try storage.recordStart(profile.id, version: "161.0", at: Date())
                let saved = try storage.read(profile.id)
                #expect(saved.startURL == startURL)
                #expect(ExternalBrowserInstallation.arguments(data: storage.browserData(profile.id),
                    cache: storage.cache(profile.id), browser: storage.browser, launchPage: saved.launchPage).last == startURL)
            }
            let bare = try chrome.create(name: "B", startURL: "example.com/catalog")
            #expect(bare.startURL == "https://example.com/catalog")
            for invalid in ["file:///tmp/example", "javascript:alert(1)", "https://user:password@example.com/",
                            "https://example.com/path\nnew-line", "https://example.com\\fake"] {
                #expect(throws: ExternalBrowserError.self) { try chrome.create(name: "Rejected", startURL: invalid) }
            }
            #expect(try chrome.list().map(\.name) == ["A", "B"])
        }
    }

    @Test func firefoxUsesSeparateApplicationAndProfileDirectories() throws {
        try withStorage { chrome in
            let firefox = ExternalBrowserProfileStorage(paths: chrome.paths, browser: .firefox)
            let chromeProfile = try chrome.create(name: "A")
            let firefoxProfile = try firefox.create(name: "A")
            let data = firefox.browserData(firefoxProfile.id)
            let cache = firefox.cache(firefoxProfile.id)
            #expect(try chrome.list().map(\.id) == [chromeProfile.id])
            #expect(try firefox.list().map(\.id) == [firefoxProfile.id])
            #expect(throws: ExternalBrowserError.self) { try firefox.read(chromeProfile.id) }
            #expect(firefox.directory(firefoxProfile.id).deletingLastPathComponent().lastPathComponent
                    == "ExternalFirefoxProfiles")
            #expect(cache.lastPathComponent == "AppData")
            let executable = ExternalBrowserKind.firefox.executableURL
            let installation = ExternalBrowserInstallation(executable: executable, version: "150.0.3", browser: .firefox)
            let args = ExternalBrowserInstallation.arguments(data: data, cache: cache, browser: .firefox)
            #expect(args == ["--no-remote", "--profile", data.path, "about:blank"])
            let request = BrowserProcessArguments(executablePath: executable.path, arguments: [executable.path] + args)
            #expect(installation.matchesProfile(request, data: data))
            let duplicate = BrowserProcessArguments(executablePath: executable.path,
                arguments: [executable.path] + args + ["--profile", "/unrelated"])
            #expect(!installation.matchesProfile(duplicate, data: data))
            let startURL = "http://127.0.0.1:49152/owned-fixture"
            let withPage = ExternalBrowserInstallation.arguments(data: data, cache: cache, browser: .firefox, launchPage: startURL)
            let edited = BrowserProcessArguments(executablePath: executable.path, arguments: [executable.path] + withPage)
            #expect(installation.matchesProfile(edited, data: data, launchPage: startURL))
            #expect(!installation.matchesProfile(edited, data: data))
            #expect(!installation.matchesProfile(request, data: data, launchPage: startURL))
            #expect(ExternalBrowserInstallation.environment(data: data, cache: cache, browser: .firefox) == [
                "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
                "MOZ_APP_DATA": cache.path, "MOZ_LOCAL_APP_DATA": cache.path,
                "XRE_PROFILE_PATH": data.path, "XRE_PROFILE_LOCAL_PATH": data.path
            ])
            #expect(try ExternalBrowserInstallation.versionParts("150.0.3", browser: .firefox) == [150, 0, 3, 0])
            #expect(throws: ExternalBrowserError.self) { try installation.requireNoDowngrade(from: "150.0.4") }
        }
    }

    @Test func firefoxRequiresAKernelLockAndRejectsSymlink() throws {
        try withStorage { chrome in
            let firefox = ExternalBrowserProfileStorage(paths: chrome.paths, browser: .firefox)
            let profile = try firefox.create(name: "A")
            let data = firefox.browserData(profile.id)
            let lock = data.appendingPathComponent(".parentlock")
            #expect(try ExternalBrowserInstallation.firefoxProfileLockPID(in: data) == nil)
            try firefox.paths.writePrivateFile(Data(), to: lock)
            #expect(try ExternalBrowserInstallation.firefoxProfileLockPID(in: data) == nil)
            try FileManager.default.removeItem(at: lock)
            let sentinel = firefox.cache(profile.id).appendingPathComponent("sentinel")
            let original = Data("owned".utf8)
            try firefox.paths.writePrivateFile(original, to: sentinel)
            try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: sentinel)
            #expect(throws: ExternalBrowserError.self) {
                try ExternalBrowserInstallation.firefoxProfileLockPID(in: data)
            }
            #expect(try Data(contentsOf: sentinel) == original)
        }
    }

    private func withStorage(_ run: (ExternalBrowserProfileStorage) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("neantik-external-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try run(ExternalBrowserProfileStorage(paths: AppPaths(rootDirectory: root)))
    }
}
