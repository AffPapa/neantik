import AppKit
import Combine
import Darwin
import Foundation
import Security

enum ExternalBrowserKind: Sendable {
    case chrome
    case firefox

    var displayName: String { self == .chrome ? "Chrome" : "Firefox" }
    var bundleIdentifier: String { self == .chrome ? "com.google.Chrome" : "org.mozilla.firefox" }
    var developerTeam: String { self == .chrome ? "EQHXZ8M8AV" : "43AQ936H96" }
    var applicationURL: URL {
        URL(fileURLWithPath: self == .chrome ? "/Applications/Google Chrome.app" : "/Applications/Firefox.app",
            isDirectory: true)
    }
    var executableURL: URL {
        applicationURL.appendingPathComponent(self == .chrome ? "Contents/MacOS/Google Chrome" : "Contents/MacOS/firefox")
    }

    var downloadURL: URL {
        self == .chrome ? URL(string: "https://www.google.com/chrome/")! : URL(string: "https://www.mozilla.org/firefox/new/")!
    }
}

struct ExternalBrowserProfile: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let createdAt: Date
    let startURL: String?
    var lastProcessStart: Date?
    var lastBrowserVersion: String?

    var launchPage: String { startURL ?? "about:blank" }

    // Preserve the original external Chrome sidecar record on disk.
    enum CodingKeys: String, CodingKey {
        case id, name, createdAt, startURL, lastProcessStart
        case lastBrowserVersion = "lastChromeVersion"
    }
}

enum ExternalBrowserError: LocalizedError {
    case missing(ExternalBrowserKind)
    case signature
    case policy
    case busy
    case invalidName
    case invalidStartURL
    case missingProfileData
    case unsafeStorage
    case olderVersion
    case unverifiableProcess

    var errorDescription: String? {
        let key: String
        switch self {
        case .missing(let browser):
            return String(format: NSLocalizedString("Не найден %@ в папке «Программы».", comment: "External browser missing"),
                          browser.displayName)
        case .signature: key = "Не удалось подтвердить подпись внешнего браузера."
        case .policy: key = "Политика Chrome меняет папку данных или кэша. Отдельный профиль не запущен."
        case .busy: key = "Профиль уже используется. Выйди из этого экземпляра браузера и повтори."
        case .invalidName: key = "Введи имя профиля длиной от 1 до 80 символов."
        case .invalidStartURL: key = "Введи адрес стартовой страницы, например https://example.com."
        case .missingProfileData:
            key = "Папка данных профиля отсутствует. Верни её на прежнее место и повтори запуск."
        case .unsafeStorage: key = "Не удалось подтвердить безопасность папки внешнего профиля."
        case .olderVersion: key = "Этот профиль открывался в более новой версии браузера. Обнови браузер и повтори."
        case .unverifiableProcess: key = "NeAntik не смог подтвердить процесс внешнего профиля."
        }
        return NSLocalizedString(key, comment: "External browser error")
    }
}

struct ExternalBrowserProfileStorage {
    private static let metadataByteLimit = 16_384
    private static let maximumStartURLBytes = 4_096

    let paths: AppPaths
    let browser: ExternalBrowserKind

    init(paths: AppPaths, browser: ExternalBrowserKind = .chrome) {
        self.paths = paths
        self.browser = browser
    }

    private var root: URL {
        paths.rootDirectory.appendingPathComponent(
            browser == .chrome ? "ExternalChromeProfiles" : "ExternalFirefoxProfiles", isDirectory: true)
    }

    func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func browserData(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("BrowserData", isDirectory: true)
    }

    func cache(_ id: UUID) -> URL {
        directory(id).appendingPathComponent(browser == .chrome ? "Cache" : "AppData", isDirectory: true)
    }

    private func metadata(_ id: UUID) -> URL {
        directory(id).appendingPathComponent("profile.json")
    }

    func list() throws -> [ExternalBrowserProfile] {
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
                return try readMetadata(id)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func create(name: String, startURL: String = "", now: Date = Date()) throws -> ExternalBrowserProfile {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.count),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ExternalBrowserError.invalidName }
        let startURL = try Self.normalizedStartURL(startURL)
        let profile = ExternalBrowserProfile(id: UUID(), name: name, createdAt: now, startURL: startURL)
        let encoded = try JSONEncoder().encode(profile)
        // Leave room for the browser version and timestamp recorded at launch.
        guard encoded.count <= Self.metadataByteLimit - 256 else { throw ExternalBrowserError.invalidName }
        try requirePrivateDirectory(paths.rootDirectory)
        try ensureNewOrPrivateDirectory(root)
        try paths.createPrivateDirectoryExclusively(directory(profile.id))
        try paths.createPrivateDirectoryExclusively(browserData(profile.id))
        try paths.createPrivateDirectoryExclusively(cache(profile.id))
        try paths.createPrivateFileExclusively(encoded, at: metadata(profile.id))
        return profile
    }

    func read(_ id: UUID) throws -> ExternalBrowserProfile {
        try requirePrivateDirectory(paths.rootDirectory)
        try requirePrivateDirectory(root)
        try requirePrivateDirectory(directory(id))
        for folder in [browserData(id), cache(id)] {
            guard try paths.privateFileEntryIdentity(folder) != nil else {
                throw ExternalBrowserError.missingProfileData
            }
            try requirePrivateDirectory(folder)
        }
        return try readMetadata(id)
    }

    private func readMetadata(_ id: UUID) throws -> ExternalBrowserProfile {
        let file = metadata(id)
        // Validate the opened inode and read from that same descriptor.
        // Nonblocking open also avoids waiting on a nonregular replacement.
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw ExternalBrowserError.unsafeStorage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var attributes = stat()
        guard Darwin.fstat(descriptor, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_uid == geteuid(), attributes.st_nlink == 1,
              attributes.st_mode & 0o077 == 0, (1...Int64(Self.metadataByteLimit)).contains(attributes.st_size)
        else { throw ExternalBrowserError.unsafeStorage }
        guard let data = try handle.read(upToCount: Self.metadataByteLimit + 1),
              !data.isEmpty, data.count <= Self.metadataByteLimit
        else { throw ExternalBrowserError.unsafeStorage }
        let profile = try JSONDecoder().decode(ExternalBrowserProfile.self, from: data)
        guard profile.id == id else { throw ExternalBrowserError.unsafeStorage }
        if let startURL = profile.startURL {
            guard try Self.normalizedStartURL(startURL) == startURL else { throw ExternalBrowserError.invalidStartURL }
        }
        return profile
    }

    private static func normalizedStartURL(_ value: String) throws -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text == "about:blank" { return nil }
        guard text.utf8.count <= maximumStartURLBytes,
              !text.contains("\\"),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = BrowserStartURL.validate(text),
              url.absoluteString.utf8.count <= maximumStartURLBytes
        else { throw ExternalBrowserError.invalidStartURL }
        return url.absoluteString
    }

    func recordStart(_ id: UUID, version: String, at date: Date) throws {
        var profile = try read(id)
        profile.lastProcessStart = date
        profile.lastBrowserVersion = version
        try paths.writePrivateFile(JSONEncoder().encode(profile), to: metadata(id))
    }

    func recordVersionBeforeLaunch(_ id: UUID, version: String) throws {
        var profile = try read(id)
        guard profile.lastBrowserVersion != version else { return }
        profile.lastBrowserVersion = version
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
        guard let resolved = realpath(path, nil) else { throw ExternalBrowserError.unsafeStorage }
        defer { free(resolved) }
        var attributes = stat()
        guard String(cString: resolved) == permittedPath,
              lstat(path, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              attributes.st_uid == geteuid(),
              attributes.st_mode & 0o077 == 0
        else { throw ExternalBrowserError.unsafeStorage }
    }
}

struct ExternalBrowserInstallation: Sendable {
    let executable: URL
    let version: String
    let browser: ExternalBrowserKind

    init(executable: URL, version: String, browser: ExternalBrowserKind = .chrome) {
        self.executable = executable
        self.version = version
        self.browser = browser
    }

    static func verify(_ browser: ExternalBrowserKind) throws -> Self {
        let appURL = browser.applicationURL
        if isMissing(at: appURL) { throw ExternalBrowserError.missing(browser) }
        guard let bundle = Bundle(url: appURL), bundle.bundleIdentifier == browser.bundleIdentifier,
              let binary = bundle.executableURL,
              binary.path == browser.executableURL.path,
              binary.resolvingSymlinksInPath().path == binary.path,
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              (try? versionParts(version, browser: browser)) != nil
        else { throw ExternalBrowserError.signature }
        var code: SecStaticCode?
        let requirement = try designatedRequirement(browser)
        guard SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw ExternalBrowserError.signature }
        return Self(executable: binary, version: version, browser: browser)
    }

    static func isMissing(at appURL: URL) -> Bool {
        var attributes = stat()
        return lstat(appURL.path, &attributes) != 0 && errno == ENOENT
    }

    func requireLocalDataPolicy() throws {
        guard browser == .chrome else { return }
        let domain = browser.bundleIdentifier as CFString
        guard CFPreferencesAppSynchronize(domain) else { throw ExternalBrowserError.policy }
        for key in ["UserDataDir", "DiskCacheDir"] {
            let preference = key as CFString
            guard !CFPreferencesAppValueIsForced(preference, domain),
                  CFPreferencesCopyAppValue(preference, domain) == nil
            else { throw ExternalBrowserError.policy }
        }
    }

    func matchesLiveProcess(pid: pid_t) -> Bool {
        guard let requirement = try? Self.designatedRequirement(browser) else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code) == errSecSuccess,
              let code else { return false }
        return SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }

    private static func designatedRequirement(_ browser: ExternalBrowserKind) throws -> SecRequirement {
        var requirement: SecRequirement?
        let expression = #"anchor apple generic and identifier "\#(browser.bundleIdentifier)" and certificate leaf[subject.OU] = "\#(browser.developerTeam)""#
        guard SecRequirementCreateWithString(expression as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { throw ExternalBrowserError.signature }
        return requirement
    }

    static func versionParts(_ version: String, browser: ExternalBrowserKind = .chrome) throws -> [Int] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        let minimum = browser == .chrome ? 4 : 2
        guard (minimum...4).contains(parts.count), numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 })
        else { throw ExternalBrowserError.signature }
        return numbers + Array(repeating: 0, count: 4 - numbers.count)
    }

    func requireNoDowngrade(from oldVersion: String?) throws {
        guard let oldVersion else { return }
        if try Self.versionParts(version, browser: browser).lexicographicallyPrecedes(
            Self.versionParts(oldVersion, browser: browser)) {
            throw ExternalBrowserError.olderVersion
        }
    }

    static func arguments(data: URL, cache: URL, browser: ExternalBrowserKind = .chrome,
                          launchPage: String = "about:blank") -> [String] {
        if browser == .firefox { return firefoxArguments(data: data, launchPage: launchPage) }
        return [
            "--user-data-dir=\(data.path)", "--disk-cache-dir=\(cache.path)",
            "--no-first-run", "--no-default-browser-check", "--disable-sync",
            "--disable-background-mode", launchPage
        ]
    }

    private static func firefoxArguments(data: URL, launchPage: String) -> [String] {
        ["--no-remote", "--profile", data.path, launchPage]
    }

    static func environment(data: URL, cache: URL, browser: ExternalBrowserKind) -> [String: String] {
        var environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        if browser == .firefox {
            environment["MOZ_APP_DATA"] = cache.path
            environment["MOZ_LOCAL_APP_DATA"] = cache.path
            environment["XRE_PROFILE_PATH"] = data.path
            environment["XRE_PROFILE_LOCAL_PATH"] = data.path
        }
        return environment
    }

    func matchesProfile(_ process: BrowserProcessArguments, data: URL,
                        launchPage: String = "about:blank") -> Bool {
        guard process.executablePath == executable.path else { return false }
        if browser == .firefox {
            let request = Self.firefoxArguments(data: data, launchPage: launchPage)
            return Array(process.arguments.dropFirst()) == request
        }
        let dataFlags = process.arguments.filter { $0 == "--user-data-dir" || $0.hasPrefix("--user-data-dir=") }
        return dataFlags == ["--user-data-dir=\(data.path)"]
    }

    func profileOwnerPID(in data: URL) throws -> pid_t? {
        switch browser {
        case .chrome: return try Self.singletonPID(in: data)
        case .firefox: return try Self.firefoxProfileLockPID(in: data)
        }
    }

    static func firefoxProfileLockPID(in data: URL) throws -> pid_t? {
        let lock = data.appendingPathComponent(".parentlock")
        let descriptor = Darwin.open(lock.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw ExternalBrowserError.unverifiableProcess
        }
        defer { Darwin.close(descriptor) }
        var held = stat(), named = stat()
        guard fstat(descriptor, &held) == 0, held.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              held.st_uid == geteuid(), held.st_nlink == 1, held.st_mode & 0o022 == 0 else {
            throw ExternalBrowserError.unverifiableProcess
        }
        var request = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(descriptor, F_GETLK, &request) == 0, lstat(lock.path, &named) == 0,
              held.st_dev == named.st_dev, held.st_ino == named.st_ino else {
            throw ExternalBrowserError.unverifiableProcess
        }
        if request.l_type == Int16(F_UNLCK) { return nil }
        guard request.l_type == Int16(F_WRLCK), request.l_pid > 1 else {
            throw ExternalBrowserError.unverifiableProcess
        }
        return request.l_pid
    }

    // Chrome writes this lock in the effective data directory. argv by
    // itself only shows which directory the manager requested.
    static func singletonPID(in data: URL) throws -> pid_t? {
        let lock = data.appendingPathComponent("SingletonLock")
        var attributes = stat()
        if lstat(lock.path, &attributes) != 0 {
            if errno == ENOENT { return nil }
            throw ExternalBrowserError.unverifiableProcess
        }
        guard attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK),
              attributes.st_uid == geteuid(),
              let name = try? FileManager.default.destinationOfSymbolicLink(atPath: lock.path),
              let separator = name.lastIndex(of: "-"),
              !name.contains("/"), separator != name.startIndex,
              let pid = pid_t(name[name.index(after: separator)...]), pid > 0
        else { throw ExternalBrowserError.unverifiableProcess }
        return pid
    }
}

@MainActor
final class ExternalBrowserProfiles: ObservableObject {
    enum State: Equatable {
        case starting
        case running
        case stopping
        case unconfirmed
    }

    private struct Session {
        let process: Process
        let identity: BrowserProcessKernelIdentity?
        let installation: ExternalBrowserInstallation
        let data: URL
        let launchPage: String
        let lease: PrivateFileGuardLease
    }

    let browser: ExternalBrowserKind
    @Published private(set) var profiles: [ExternalBrowserProfile] = []
    @Published private(set) var states: [UUID: State] = [:]
    @Published private(set) var installationMissing = false
    @Published var error: String?
    private var sessions: [UUID: Session] = [:]
    private let inspector = DarwinBrowserProcessInventoryProvider()

    init(browser: ExternalBrowserKind = .chrome) { self.browser = browser }

    func reload(paths: AppPaths) {
        refreshInstallation()
        do { profiles = try ExternalBrowserProfileStorage(paths: paths, browser: browser).list() }
        catch { self.error = error.localizedDescription }
    }

    func refreshInstallation() {
        installationMissing = ExternalBrowserInstallation.isMissing(at: browser.applicationURL)
    }

    func create(name: String, startURL: String, paths: AppPaths) -> Bool {
        do {
            try ApplicationInstallLifecycle.requireNewWork()
            let profile = try ExternalBrowserProfileStorage(paths: paths, browser: browser)
                .create(name: name, startURL: startURL)
            profiles.append(profile)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func open(_ id: UUID, paths: AppPaths) {
        guard states[id] == nil else { return }
        refreshInstallation()
        guard !installationMissing else { return }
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
                let product = browser
                let installation = try await Task.detached { try ExternalBrowserInstallation.verify(product) }.value
                try admission.requireSafePressure()
                let storage = ExternalBrowserProfileStorage(paths: paths, browser: product)
                _ = try storage.read(id)
                let lease = try paths.acquireExternalBrowserGuard(in: storage.directory(id))
                let lockedProfile = try storage.read(id)
                let data = storage.browserData(id)
                try installation.requireNoDowngrade(from: lockedProfile.lastBrowserVersion)
                try await requireUnusedData(data)
                if let owner = try installation.profileOwnerPID(in: data),
                   DarwinBrowserProcessInventoryProvider.isProcessAlive(owner) {
                    throw ExternalBrowserError.busy
                }
                try admission.requireSafePressure()
                try installation.requireLocalDataPolicy()
                let process = Process()
                process.executableURL = installation.executable
                process.arguments = ExternalBrowserInstallation.arguments(data: data, cache: storage.cache(id),
                                                                         browser: product, launchPage: lockedProfile.launchPage)
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                // Do not pass the manager's diagnostics or test environment
                // to the user's installed browser.
                process.environment = ExternalBrowserInstallation.environment(data: data, cache: storage.cache(id), browser: product)
                process.terminationHandler = { [weak self] stopped in
                    let pid = stopped.processIdentifier
                    Task { @MainActor [weak self] in self?.didExit(id: id, pid: pid) }
                }
                try storage.recordVersionBeforeLaunch(id, version: installation.version)
                try lease.validateHeldFile(at: storage.directory(id).appendingPathComponent(".launch.lock"))
                try process.run()
                let identity = DarwinBrowserProcessInventoryProvider.currentProcessIdentity(process.processIdentifier)
                let session = Session(process: process, identity: identity, installation: installation, data: data,
                                      launchPage: lockedProfile.launchPage, lease: lease)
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
                    self.error = ExternalBrowserError.unverifiableProcess.localizedDescription
                }
            } catch ExternalBrowserError.missing {
                installationMissing = true
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func close(_ id: UUID) {
        guard let session = sessions[id], confirms(session),
              let app = NSRunningApplication(processIdentifier: session.process.processIdentifier),
              !app.isTerminated, app.terminate() else {
            self.error = ExternalBrowserError.unverifiableProcess.localizedDescription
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
            self.error = ExternalBrowserError.unverifiableProcess.localizedDescription
        }
    }

    func recheck(_ id: UUID, paths: AppPaths) {
        if !confirmStart(id, paths: paths) {
            error = ExternalBrowserError.unverifiableProcess.localizedDescription
        }
    }

    private func confirmStart(_ id: UUID, paths: AppPaths) -> Bool {
        guard let session = sessions[id],
              NSRunningApplication(processIdentifier: session.process.processIdentifier)?.isFinishedLaunching == true,
              confirms(session) else { return false }
        let storage = ExternalBrowserProfileStorage(paths: paths, browser: browser)
        let needsDate = states[id] == .starting || states[id] == .unconfirmed
        states[id] = .running
        if needsDate {
            do { try storage.recordStart(id, version: session.installation.version, at: Date()); reload(paths: paths) }
            catch { self.error = error.localizedDescription }
        }
        return true
    }

    private func requireUnusedData(_ data: URL) async throws {
        let inventory = inspector
        let product = browser
        let state = await Task.detached {
            inventory.capture(including: product).inspectBrowserDataProcess(data)
        }.value
        switch state {
        case .absent: return
        case .found: throw ExternalBrowserError.busy
        case .unknown: throw ExternalBrowserError.unverifiableProcess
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
        if wasStarting { error = ExternalBrowserError.unverifiableProcess.localizedDescription }
    }

    private func confirms(_ session: Session) -> Bool {
        let pid = session.process.processIdentifier
        guard session.process.isRunning, let identity = session.identity,
              DarwinBrowserProcessInventoryProvider.currentProcessIdentity(pid) == identity,
              (try? session.installation.profileOwnerPID(in: session.data)) == pid,
              let args = inspector.argumentsForExternalPID(pid),
              session.installation.matchesProfile(args, data: session.data, launchPage: session.launchPage),
              session.installation.matchesLiveProcess(pid: pid)
        else { return false }
        return DarwinBrowserProcessInventoryProvider.currentProcessIdentity(pid) == identity
    }
}
