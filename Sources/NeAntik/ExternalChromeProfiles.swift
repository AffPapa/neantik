import AppKit
import Combine
import Darwin
import Foundation
import Security

struct ExternalChromeProfile: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let createdAt: Date
    var lastProcessStart: Date?
    var lastChromeVersion: String?
}

enum ExternalChromeError: LocalizedError {
    case missing
    case signature
    case policy
    case busy
    case invalidName
    case unsafeStorage
    case olderVersion
    case unverifiableProcess

    var errorDescription: String? {
        let key: String
        switch self {
        case .missing: key = "Не найден Google Chrome в папке «Программы»."
        case .signature: key = "Не удалось подтвердить подпись установленного Chrome."
        case .policy: key = "Политика Chrome меняет папку данных или кэша. Отдельный профиль не запущен."
        case .busy: key = "Профиль уже используется. Выйди из этого экземпляра Chrome и повтори."
        case .invalidName: key = "Введи имя профиля длиной от 1 до 80 символов."
        case .unsafeStorage: key = "Не удалось подтвердить безопасность папки внешнего профиля."
        case .olderVersion: key = "Этот профиль открывался в более новой версии Chrome. Обнови Chrome и повтори."
        case .unverifiableProcess: key = "NeAntik не смог подтвердить процесс внешнего профиля."
        }
        return NSLocalizedString(key, comment: "External Chrome error")
    }
}

struct ExternalChromeProfileStorage {
    let paths: AppPaths

    private var root: URL {
        paths.rootDirectory.appendingPathComponent("ExternalChromeProfiles", isDirectory: true)
    }

    func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func browserData(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("BrowserData", isDirectory: true)
    }

    func cache(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("Cache", isDirectory: true)
    }

    private func metadata(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("profile.json")
    }

    func list() throws -> [ExternalChromeProfile] {
        if try paths.privateFileEntryIdentity(root) == nil { return [] }
        try requirePrivateDirectory(paths.rootDirectory)
        try requirePrivateDirectory(root)
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .compactMap { url in
                guard let id = UUID(uuidString: url.lastPathComponent),
                      id.uuidString == url.lastPathComponent else { return nil }
                try requirePrivateDirectory(url)
                // Creation publishes metadata last. A partially created
                // directory cannot be selected or adopted as a profile.
                guard try paths.privateFileEntryKind(metadata(id)) != .missing else { return nil }
                return try read(id)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func create(name: String, now: Date = Date()) throws -> ExternalChromeProfile {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.count),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ExternalChromeError.invalidName }
        try requirePrivateDirectory(paths.rootDirectory)
        try ensureNewOrPrivateDirectory(root)
        let profile = ExternalChromeProfile(id: UUID(), name: name, createdAt: now)
        try paths.createPrivateDirectoryExclusively(directory(profile.id))
        try paths.createPrivateDirectoryExclusively(browserData(profile.id))
        try paths.createPrivateDirectoryExclusively(cache(profile.id))
        try paths.createPrivateFileExclusively(JSONEncoder().encode(profile), at: metadata(profile.id))
        return profile
    }

    func read(_ id: UUID) throws -> ExternalChromeProfile {
        try requirePrivateDirectory(paths.rootDirectory)
        try requirePrivateDirectory(root)
        try requirePrivateDirectory(directory(id))
        try requirePrivateDirectory(browserData(id))
        try requirePrivateDirectory(cache(id))
        let file = metadata(id)
        var attributes = stat()
        guard lstat(file.path, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_uid == geteuid(), attributes.st_nlink == 1,
              attributes.st_mode & 0o077 == 0, (1...16_384).contains(attributes.st_size)
        else { throw ExternalChromeError.unsafeStorage }
        let profile = try JSONDecoder().decode(ExternalChromeProfile.self, from: Data(contentsOf: file))
        guard profile.id == id else { throw ExternalChromeError.unsafeStorage }
        return profile
    }

    func recordStart(_ id: UUID, version: String, at date: Date) throws {
        var profile = try read(id)
        profile.lastProcessStart = date
        profile.lastChromeVersion = version
        try paths.writePrivateFile(JSONEncoder().encode(profile), to: metadata(id))
    }

    func recordVersionBeforeLaunch(_ id: UUID, version: String) throws {
        var profile = try read(id)
        guard profile.lastChromeVersion != version else { return }
        profile.lastChromeVersion = version
        try paths.writePrivateFile(JSONEncoder().encode(profile), to: metadata(id))
    }

    private func ensureNewOrPrivateDirectory(_ url: URL) throws {
        if try paths.privateFileEntryIdentity(url) == nil {
            do { try paths.createPrivateDirectoryExclusively(url) }
            catch let error as POSIXError where error.code == .EEXIST { /* concurrent creation */ }
        }
        try requirePrivateDirectory(url)
    }

    private func requirePrivateDirectory(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        let permittedPath = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        guard let resolved = realpath(path, nil) else { throw ExternalChromeError.unsafeStorage }
        defer { free(resolved) }
        var attributes = stat()
        guard String(cString: resolved) == permittedPath,
              lstat(path, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              attributes.st_uid == geteuid(),
              attributes.st_mode & 0o077 == 0
        else { throw ExternalChromeError.unsafeStorage }
    }
}

struct ExternalChromeInstallation: Sendable {
    static let bundleIdentifier = "com.google.Chrome"
    private static let appURL = URL(fileURLWithPath: "/Applications/Google Chrome.app", isDirectory: true)
    let executable: URL
    let version: String

    static func verify() throws -> Self {
        guard let bundle = Bundle(url: appURL), bundle.bundleIdentifier == bundleIdentifier,
              let binary = bundle.executableURL,
              binary.path == appURL.appendingPathComponent("Contents/MacOS/Google Chrome").path,
              binary.resolvingSymlinksInPath().path == binary.path,
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              (try? versionParts(version)) != nil
        else { throw ExternalChromeError.missing }
        var code: SecStaticCode?
        let requirement = try designatedRequirement()
        guard SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw ExternalChromeError.signature }
        return Self(executable: binary, version: version)
    }

    static func requireLocalDataPolicy() throws {
        let domain = bundleIdentifier as CFString
        guard CFPreferencesAppSynchronize(domain) else { throw ExternalChromeError.policy }
        for key in ["UserDataDir", "DiskCacheDir"] {
            let preference = key as CFString
            guard !CFPreferencesAppValueIsForced(preference, domain),
                  CFPreferencesCopyAppValue(preference, domain) == nil
            else { throw ExternalChromeError.policy }
        }
    }

    static func matchesLiveProcess(pid: pid_t) -> Bool {
        guard let requirement = try? designatedRequirement() else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }

    private static func designatedRequirement() throws -> SecRequirement {
        var requirement: SecRequirement?
        let expression = #"anchor apple generic and identifier "com.google.Chrome" and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        guard SecRequirementCreateWithString(expression as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { throw ExternalChromeError.signature }
        return requirement
    }

    static func versionParts(_ version: String) throws -> [Int] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard parts.count == 4, numbers.count == 4, numbers.allSatisfy({ $0 >= 0 })
        else { throw ExternalChromeError.signature }
        return numbers
    }

    func requireNoDowngrade(from oldVersion: String?) throws {
        guard let oldVersion else { return }
        if try Self.versionParts(version).lexicographicallyPrecedes(Self.versionParts(oldVersion)) {
            throw ExternalChromeError.olderVersion
        }
    }

    static func arguments(data: URL, cache: URL) -> [String] {
        [
            "--user-data-dir=\(data.path)", "--disk-cache-dir=\(cache.path)",
            "--no-first-run", "--no-default-browser-check", "--disable-sync",
            "--disable-background-mode", "about:blank"
        ]
    }

    static func matchesProfile(_ process: BrowserProcessArguments, executable: URL, data: URL) -> Bool {
        let dataFlags = process.arguments.filter { $0 == "--user-data-dir" || $0.hasPrefix("--user-data-dir=") }
        return process.executablePath == executable.path && dataFlags == ["--user-data-dir=\(data.path)"]
    }

    // Chrome writes this lock in the effective data directory. argv by
    // itself only shows which directory the manager requested.
    static func singletonPID(in data: URL) throws -> pid_t? {
        let lock = data.appendingPathComponent("SingletonLock")
        var attributes = stat()
        if lstat(lock.path, &attributes) != 0 {
            if errno == ENOENT { return nil }
            throw ExternalChromeError.unverifiableProcess
        }
        guard attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK),
              attributes.st_uid == geteuid(),
              let name = try? FileManager.default.destinationOfSymbolicLink(atPath: lock.path),
              let separator = name.lastIndex(of: "-"),
              !name.contains("/"), separator != name.startIndex,
              let pid = pid_t(name[name.index(after: separator)...]), pid > 0
        else { throw ExternalChromeError.unverifiableProcess }
        return pid
    }
}

@MainActor
final class ExternalChromeProfiles: ObservableObject {
    enum State: Equatable {
        case starting
        case running
        case stopping
        case unconfirmed
    }

    private struct Session {
        let process: Process
        let identity: BrowserProcessKernelIdentity?
        let executable: URL
        let data: URL
        let version: String
        let lease: PrivateFileGuardLease
    }

    @Published private(set) var profiles: [ExternalChromeProfile] = []
    @Published private(set) var states: [UUID: State] = [:]
    @Published var error: String?
    private var sessions: [UUID: Session] = [:]
    private let inspector = DarwinBrowserProcessInventoryProvider()

    func reload(paths: AppPaths) {
        do { profiles = try ExternalChromeProfileStorage(paths: paths).list() }
        catch { self.error = error.localizedDescription }
    }

    func create(name: String, paths: AppPaths) -> Bool {
        do {
            try ApplicationInstallLifecycle.requireNewWork()
            let profile = try ExternalChromeProfileStorage(paths: paths).create(name: name)
            profiles.append(profile)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func open(_ id: UUID, paths: AppPaths) {
        guard states[id] == nil else { return }
        let admission = ManagerLaunchAdmission.shared
        let token: UUID
        do { token = try admission.begin(profileID: id) }
        catch { self.error = error.localizedDescription; return }
        states[id] = .starting

        Task {
            var launched = false
            defer {
                admission.finish(token: token, launched: launched)
                if !launched { states[id] = nil }
            }
            do {
                let installation = try await Task.detached { try ExternalChromeInstallation.verify() }.value
                try admission.requireSafePressure()
                let storage = ExternalChromeProfileStorage(paths: paths)
                _ = try storage.read(id)
                let lease = try paths.acquireExternalChromeGuard(in: storage.directory(id))
                let lockedProfile = try storage.read(id)
                let data = storage.browserData(id)
                try installation.requireNoDowngrade(from: lockedProfile.lastChromeVersion)
                try await requireUnusedData(data)
                if let owner = try ExternalChromeInstallation.singletonPID(in: data),
                   DarwinBrowserProcessInventoryProvider.isProcessAlive(owner) {
                    throw ExternalChromeError.busy
                }
                try admission.requireSafePressure()
                try ExternalChromeInstallation.requireLocalDataPolicy()
                let process = Process()
                process.executableURL = installation.executable
                process.arguments = ExternalChromeInstallation.arguments(data: data, cache: storage.cache(id))
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                // Do not pass the manager's diagnostics or test environment
                // to the user's installed browser.
                process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
                process.terminationHandler = { [weak self] stopped in
                    let pid = stopped.processIdentifier
                    Task { @MainActor [weak self] in self?.didExit(id: id, pid: pid) }
                }
                try storage.recordVersionBeforeLaunch(id, version: installation.version)
                try lease.validateHeldFile(at: storage.directory(id).appendingPathComponent(".launch.lock"))
                try process.run()
                let identity = DarwinBrowserProcessInventoryProvider.currentProcessIdentity(process.processIdentifier)
                let session = Session(process: process, identity: identity, executable: installation.executable,
                                      data: data, version: installation.version, lease: lease)
                sessions[id] = session
                launched = true
                for _ in 0..<40 {
                    guard process.isRunning else { break }
                    if confirmStart(id, paths: paths) {
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if sessions[id] != nil {
                    states[id] = .unconfirmed
                    self.error = ExternalChromeError.unverifiableProcess.localizedDescription
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func close(_ id: UUID) {
        guard let session = sessions[id], confirms(session),
              let app = NSRunningApplication(processIdentifier: session.process.processIdentifier),
              !app.isTerminated, app.terminate() else {
            self.error = ExternalChromeError.unverifiableProcess.localizedDescription
            return
        }
        states[id] = .stopping
        let endingPID = session.process.processIdentifier
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, self.states[id] == .stopping,
                  let current = self.sessions[id], current.process.processIdentifier == endingPID
            else { return }
            self.states[id] = self.confirms(current) ? .running : .unconfirmed
            self.error = ExternalChromeError.unverifiableProcess.localizedDescription
        }
    }

    func recheck(_ id: UUID, paths: AppPaths) {
        if !confirmStart(id, paths: paths) {
            error = ExternalChromeError.unverifiableProcess.localizedDescription
        }
    }

    private func confirmStart(_ id: UUID, paths: AppPaths) -> Bool {
        guard let session = sessions[id],
              NSRunningApplication(processIdentifier: session.process.processIdentifier)?.isFinishedLaunching == true,
              confirms(session) else { return false }
        let storage = ExternalChromeProfileStorage(paths: paths)
        let needsDate = states[id] == .starting || states[id] == .unconfirmed
        states[id] = .running
        if needsDate {
            do { try storage.recordStart(id, version: session.version, at: Date()); reload(paths: paths) }
            catch { self.error = error.localizedDescription }
        }
        return true
    }

    private func requireUnusedData(_ data: URL) async throws {
        let inventory = inspector
        let state = await Task.detached {
            inventory.capture(includingExternalChrome: true).inspectBrowserDataProcess(data)
        }.value
        switch state {
        case .absent: return
        case .found: throw ExternalChromeError.busy
        case .unknown: throw ExternalChromeError.unverifiableProcess
        }
    }

    private func didExit(id: UUID, pid: pid_t) {
        guard let session = sessions[id], session.process.processIdentifier == pid else { return }
        let wasStarting = states[id] == .starting
        // The stop observer can outlive the process. Unlock explicitly on
        // exit, before re-enabling the next launch. Its fresh inventory will
        // still refuse any leftover browser child holding this data directory.
        session.lease.release()
        sessions[id] = nil
        states[id] = nil
        if wasStarting { error = ExternalChromeError.unverifiableProcess.localizedDescription }
    }

    private func confirms(_ session: Session) -> Bool {
        let pid = session.process.processIdentifier
        guard session.process.isRunning, let identity = session.identity,
              DarwinBrowserProcessInventoryProvider.currentProcessIdentity(pid) == identity,
              (try? ExternalChromeInstallation.singletonPID(in: session.data)) == pid,
              let args = inspector.argumentsForExternalPID(pid),
              ExternalChromeInstallation.matchesProfile(args, executable: session.executable, data: session.data),
              ExternalChromeInstallation.matchesLiveProcess(pid: pid)
        else { return false }
        return DarwinBrowserProcessInventoryProvider.currentProcessIdentity(pid) == identity
    }
}
