import Foundation
import Testing
@testable import NeAntik

struct ExternalChromeProfilesTests {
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
            #expect(throws: ExternalChromeError.self) { try storage.read(profile.id) }
            #expect(throws: ExternalChromeError.self) {
                try storage.recordVersionBeforeLaunch(profile.id, version: "158.0.8127.91")
            }
            #expect(try storage.read(other.id).lastChromeVersion == nil)
            let overwritten = storage.directory(other.id).appendingPathComponent("profile.json")
            try storage.paths.writePrivateFile(JSONEncoder().encode(profile), to: overwritten)
            #expect(throws: ExternalChromeError.self) { try storage.read(other.id) }
        }
    }

    @Test func dataFenceAndVersionComparison() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let data = storage.browserData(profile.id)
            let executable = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
            let args = ExternalChromeInstallation.arguments(data: data, cache: storage.cache(profile.id))
            #expect(ExternalChromeInstallation.matchesProfile(
                BrowserProcessArguments(executablePath: executable.path, arguments: args), executable: executable, data: data
            ))
            let duplicate = BrowserProcessArguments(executablePath: executable.path,
                arguments: args + ["--user-data-dir", "/unrelated"])
            #expect(!ExternalChromeInstallation.matchesProfile(duplicate, executable: executable, data: data))
            #expect(try ExternalChromeInstallation.singletonPID(in: data) == nil)
            try FileManager.default.createSymbolicLink(atPath: data.appendingPathComponent("SingletonLock").path,
                                                       withDestinationPath: "test-host-1234")
            #expect(try ExternalChromeInstallation.singletonPID(in: data) == 1234)
            #expect(!args.contains(where: { $0.hasPrefix("--proxy") || $0.hasPrefix("--remote-debugging") }))
            let chrome = ExternalChromeInstallation(executable: executable, version: "158.0.8127.91")
            #expect(throws: ExternalChromeError.self) { try chrome.requireNoDowngrade(from: "158.0.8127.107") }
            try chrome.requireNoDowngrade(from: "157.0.9999.900")
            #expect(throws: ExternalChromeError.self) { try ExternalChromeInstallation.versionParts("158.0.1") }
            #expect(throws: ExternalChromeError.self) { try storage.create(name: "\n") }
        }
    }

    @Test func exitedOwnerCanReleaseBeforeOutstandingObserverIsDestroyed() throws {
        try withStorage { storage in
            let profile = try storage.create(name: "A")
            let directory = storage.directory(profile.id)
            let first = try storage.paths.acquireExternalChromeGuard(in: directory)
            let waitingObserver = first
            #expect(throws: ProfileProcessBusyError.self) {
                try storage.paths.acquireExternalChromeGuard(in: directory)
            }
            first.release()
            let next = try storage.paths.acquireExternalChromeGuard(in: directory)
            withExtendedLifetime(waitingObserver) {
                next.release()
            }
        }
    }

    private func withStorage(_ run: (ExternalChromeProfileStorage) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("neantik-external-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try run(ExternalChromeProfileStorage(paths: AppPaths(rootDirectory: root)))
    }
}
