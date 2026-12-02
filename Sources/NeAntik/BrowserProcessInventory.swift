import Darwin
import Foundation
import Security

struct BrowserProcessArguments: Equatable, Sendable {
    let executablePath: String
    let arguments: [String]
}

fileprivate struct BrowserProcessInventoryEntry: Sendable {
    let executablePath: String
    let browserDataPaths: Set<String>
    let relayOwnerIntent: Bool
    #if DEBUG
    let qualificationHasUnsafeDataPath: Bool
    #endif

    init(executablePath: String, browserDataPaths: Set<String>, relayOwnerIntent: Bool, unsafeDataPath: Bool) {
        self.executablePath = executablePath
        self.browserDataPaths = browserDataPaths
        self.relayOwnerIntent = relayOwnerIntent
        #if DEBUG
        qualificationHasUnsafeDataPath = unsafeDataPath
        #endif
    }

    var retainedByteCount: Int {
        executablePath.utf8.count +
            browserDataPaths.reduce(0) { $0 + $1.utf8.count }
    }
}

enum BrowserProcessArgumentParser {
    static let maximumArgumentCount = 4_096

    static func decode(
        _ buffer: [UInt8],
        byteCount: Int
    ) -> BrowserProcessArguments? {
        let headerSize = MemoryLayout<Int32>.size
        guard byteCount > headerSize,
              byteCount <= buffer.count
        else {
            return nil
        }

        var argumentCount = Int32()
        withUnsafeMutableBytes(of: &argumentCount) { destination in
            destination.copyBytes(from: buffer.prefix(headerSize))
        }
        guard argumentCount > 0,
              argumentCount <= maximumArgumentCount,
              Int(argumentCount) <= byteCount - headerSize
        else {
            return nil
        }

        var index = headerSize
        guard let executablePath = readNullTerminatedString(
            buffer,
            byteCount: byteCount,
            index: &index
        ), !executablePath.isEmpty
        else {
            return nil
        }
        while index < byteCount, buffer[index] == 0 {
            index += 1
        }

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argumentCount))
        for _ in 0..<Int(argumentCount) {
            guard let argument = readNullTerminatedString(
                buffer,
                byteCount: byteCount,
                index: &index
            ) else {
                return nil
            }
            arguments.append(argument)
        }
        return BrowserProcessArguments(
            executablePath: executablePath,
            arguments: arguments
        )
    }

    private static func readNullTerminatedString(
        _ buffer: [UInt8],
        byteCount: Int,
        index: inout Int
    ) -> String? {
        guard index < byteCount else {
            return nil
        }
        let start = index
        while index < byteCount, buffer[index] != 0 {
            index += 1
        }
        guard index < byteCount,
              let value = String(
                  bytes: buffer[start..<index],
                  encoding: .utf8
              )
        else {
            return nil
        }
        index += 1
        return value
    }
}

struct BrowserProcessInventory: Sendable {
    private let processes: [pid_t: BrowserProcessInventoryEntry]
    private let kernelIdentities:
        [pid_t: BrowserProcessKernelIdentity]
    private let kernelIdentityRevalidator:
        @Sendable (pid_t) -> BrowserProcessKernelIdentity?
    private let unreadableLiveProcessExists: Bool
    private let available: Bool
    private let relayOwnerCodeValidator: @Sendable (pid_t, String, BrowserProcessKernelIdentity) -> Bool
    private let riskSources: [String]

    var diagnostics: (
        isAvailable: Bool,
        hasUnreadableLiveProcess: Bool,
        retainedProcessCount: Int,
        riskSources: [String]
    ) {
        (
            isAvailable: available,
            hasUnreadableLiveProcess: unreadableLiveProcessExists,
            retainedProcessCount: processes.count,
            riskSources: riskSources
        )
    }

    init(
        processes: [pid_t: BrowserProcessArguments],
        kernelIdentities:
            [pid_t: BrowserProcessKernelIdentity] = [:],
        kernelIdentityRevalidator:
            @escaping @Sendable
                (pid_t) -> BrowserProcessKernelIdentity? = { _ in nil },
        unreadableLiveProcessExists: Bool = false,
        available: Bool = true,
        relayOwnerCodeValidator: @escaping @Sendable (pid_t, String, BrowserProcessKernelIdentity) -> Bool = { _, _, _ in false }
    ) {
        var reduced: [pid_t: BrowserProcessInventoryEntry] = [:]
        var unsafePathExists = false
        for (pid, process) in processes {
            let extraction = Self.extractBrowserDataPaths(
                from: process.arguments
            )
            reduced[pid] = BrowserProcessInventoryEntry(
                executablePath: URL(
                    fileURLWithPath: process.executablePath
                ).standardizedFileURL.path,
                browserDataPaths: extraction.paths,
                relayOwnerIntent: Self.isRelayOwnerIntent(process), unsafeDataPath: extraction.unsafePathExists
            )
            unsafePathExists =
                unsafePathExists || extraction.unsafePathExists
        }
        self.processes = reduced
        self.kernelIdentities = kernelIdentities
        self.kernelIdentityRevalidator = kernelIdentityRevalidator
        self.unreadableLiveProcessExists =
            unreadableLiveProcessExists || unsafePathExists
        self.available = available
        self.relayOwnerCodeValidator = relayOwnerCodeValidator
        riskSources = self.unreadableLiveProcessExists
            ? ["synthetic-unreadable-process"]
            : []
    }

    fileprivate init(
        reducedProcesses: [pid_t: BrowserProcessInventoryEntry],
        kernelIdentities:
            [pid_t: BrowserProcessKernelIdentity],
        kernelIdentityRevalidator:
            @escaping @Sendable
                (pid_t) -> BrowserProcessKernelIdentity?,
        unreadableLiveProcessExists: Bool,
        available: Bool,
        riskSources: [String] = [],
        relayOwnerCodeValidator: @escaping @Sendable (pid_t, String, BrowserProcessKernelIdentity) -> Bool = { _, _, _ in false }
    ) {
        processes = reducedProcesses
        self.kernelIdentities = kernelIdentities
        self.kernelIdentityRevalidator = kernelIdentityRevalidator
        self.unreadableLiveProcessExists = unreadableLiveProcessExists
        self.available = available
        self.relayOwnerCodeValidator = relayOwnerCodeValidator
        self.riskSources = riskSources
    }

    static let unavailable = BrowserProcessInventory(
        reducedProcesses: [:],
        kernelIdentities: [:],
        kernelIdentityRevalidator: { _ in nil },
        unreadableLiveProcessExists: true,
        available: false,
        riskSources: ["inventory-unavailable"]
    )

    func inspectProcess(
        _ lock: BrowserProcessLock
    ) -> BrowserProcessIdentityInspection {
        guard DarwinBrowserProcessInventoryProvider.isProcessAlive(
            lock.pid
        ) else {
            return .unrelated
        }
        guard available else {
            return .unknown
        }
        guard let process = processes[lock.pid] else {
            return .unknown
        }
        if let capturedIdentity = kernelIdentities[lock.pid],
           kernelIdentityRevalidator(lock.pid) != capturedIdentity
        {
            return .unknown
        }
        let expectedExecutable = URL(
            fileURLWithPath: lock.executablePath
        ).standardizedFileURL.path
        let expectedBrowserDataPath = URL(
            fileURLWithPath: lock.browserDataPath
        ).standardizedFileURL.path
        guard process.executablePath == expectedExecutable,
              process.browserDataPaths.contains(expectedBrowserDataPath)
        else {
            return .unrelated
        }
        return .expected
    }

    func inspectBrowserDataProcess(
        _ browserDataDirectory: URL
    ) -> BrowserDataProcessInspection {
        guard available else {
            return .unknown
        }
        let expectedPath =
            browserDataDirectory.standardizedFileURL.path
        if processes.values.contains(where: {
            $0.browserDataPaths.contains(expectedPath)
        }) {
            return .found
        }
        return unreadableLiveProcessExists ? .unknown : .absent
    }

    #if DEBUG
    /// Only the isolated qualification quit uses this stricter argv binding.
    /// Multiple data directories are never authority to close a QA process.
    func inspectExactQualificationProcess(_ lock: BrowserProcessLock) -> BrowserProcessIdentityInspection {
        guard inspectProcess(lock) == .expected else { return .unknown }
        let expected = URL(fileURLWithPath: lock.browserDataPath).standardizedFileURL.path
        guard let process = processes[lock.pid], !process.qualificationHasUnsafeDataPath,
              process.browserDataPaths == Set([expected]) else { return .unrelated }
        return .expected
    }
    #endif

    /// An unclassifiable lease may have lost its relay PID. A complete fresh
    /// inventory must prove absence of every possible owner before cleanup.
    /// This is deliberately conservative and does not exempt signed owners.
    func inspectPotentialRelayOwnerProcesses() -> BrowserDataProcessInspection {
        guard available else { return .unknown }
        if processes.values.contains(where: \.relayOwnerIntent) { return .found }
        return unreadableLiveProcessExists ? .unknown : .absent
    }

    /// Covers GUI and headless MCP managers. Another window in this PID is
    /// allowed; another same-user manager must be closed before data restore.
    /// Unknown kernel identity is never treated as proof of absence.
    func inspectOtherManagerProcesses(currentPID: pid_t = getpid()) -> BrowserDataProcessInspection {
        guard available else { return .unknown }
        for (pid, process) in processes where pid != currentPID && Self.isManagerExecutable(process.executablePath) {
            guard let identity = kernelIdentities[pid], kernelIdentityRevalidator(pid) == identity else { return .unknown }
            if process.relayOwnerIntent,
               relayOwnerCodeValidator(pid, process.executablePath, identity),
               kernelIdentityRevalidator(pid) == identity { continue }
            return .found
        }
        return unreadableLiveProcessExists ? .unknown : .absent
    }

    private static func isRelayOwnerIntent(_ process: BrowserProcessArguments) -> Bool {
        process.arguments.count == 2 && process.arguments.first == process.executablePath &&
            NeAntikLaunchIntent.parse(arguments: process.arguments).mode == .proxyRelayOwner
    }

    static func isManagerExecutable(_ path: String) -> Bool {
        // Compare canonical executable keys, including the historical manager.
        // This is a conservative data-restore guard, never a displayed label.
        // Case variants on a case-insensitive macOS volume must also block restore.
        ["neantik", "nevision"].contains(URL(fileURLWithPath: path).lastPathComponent.lowercased())
    }

    fileprivate static func reducedEntry(
        from process: BrowserProcessArguments,
        externalBrowser: ExternalBrowserKind? = nil
    ) -> (
        entry: BrowserProcessInventoryEntry,
        unsafePathExists: Bool
    ) {
        var extraction = extractBrowserDataPaths(from: process.arguments)
        if externalBrowser == .firefox,
           process.executablePath == ExternalBrowserKind.firefox.executableURL.path {
            let flags = process.arguments.indices.filter { index in
                let argument = process.arguments[index]
                return argument == "--profile" || argument == "-profile"
                    || argument.hasPrefix("--profile=") || argument.hasPrefix("-profile=")
            }
            for index in flags {
                let argument = process.arguments[index]
                let candidate: String
                if let separator = argument.firstIndex(of: "=") {
                    candidate = String(argument[argument.index(after: separator)...])
                } else if process.arguments.indices.contains(index + 1) {
                    candidate = process.arguments[index + 1]
                } else {
                    candidate = ""
                }
                guard candidate.hasPrefix("/"), !candidate.contains("\0") else {
                    extraction.unsafePathExists = true
                    continue
                }
                extraction.paths.insert(URL(fileURLWithPath: candidate).standardizedFileURL.path)
            }
            extraction.unsafePathExists = extraction.unsafePathExists || flags.count > 1
        }
        return (
            BrowserProcessInventoryEntry(
                executablePath: URL(
                    fileURLWithPath: process.executablePath
                ).standardizedFileURL.path,
                browserDataPaths: extraction.paths,
                relayOwnerIntent: isRelayOwnerIntent(process), unsafeDataPath: extraction.unsafePathExists
            ),
            extraction.unsafePathExists
        )
    }

    private static func extractBrowserDataPaths(
        from arguments: [String]
    ) -> (paths: Set<String>, unsafePathExists: Bool) {
        let prefix = "--user-data-dir="
        var paths = Set<String>()
        var unsafePathExists = false
        for argument in arguments {
            guard argument == "--user-data-dir" ||
                    argument.hasPrefix(prefix)
            else {
                continue
            }
            guard argument.hasPrefix(prefix) else {
                unsafePathExists = true
                continue
            }
            let value = String(argument.dropFirst(prefix.count))
            guard !value.isEmpty,
                  value.hasPrefix("/")
            else {
                unsafePathExists = true
                continue
            }
            paths.insert(
                URL(fileURLWithPath: value).standardizedFileURL.path
            )
        }
        return (paths, unsafePathExists)
    }
}

final class BrowserProcessInventoryCaptureCoordinator:
    @unchecked Sendable
{
    private let lock = NSLock()
    private let provider:
        @Sendable () -> BrowserProcessInventory

    init(
        provider:
            @escaping @Sendable () -> BrowserProcessInventory
    ) {
        self.provider = provider
    }

    func capture() -> BrowserProcessInventory {
        lock.lock()
        defer { lock.unlock() }
        return provider()
    }
}

final class DarwinBrowserProcessInventoryProvider: @unchecked Sendable {
    static let maximumProcessArgumentBytes = 4 * 1_024 * 1_024
    static let maximumProcessTableBytes = 64 * 1_024 * 1_024
    static let maximumProcessCount = 65_536
    static let maximumRetainedInventoryBytes = 8 * 1_024 * 1_024
    private let captureLock = NSLock()

    func capture() -> BrowserProcessInventory {
        capture(including: nil)
    }

    func capture(including browser: ExternalBrowserKind?) -> BrowserProcessInventory {
        captureLock.lock()
        defer { captureLock.unlock() }
        guard !Task.isCancelled else { return .unavailable }
        guard let processIdentities = sameUserProcessIdentities() else {
            return .unavailable
        }
        let argumentBufferCapacity = processArgumentBufferCapacity()

        var buffer = [UInt8](
            repeating: 0,
            count: argumentBufferCapacity
        )
        var processes: [pid_t: BrowserProcessInventoryEntry] = [:]
        processes.reserveCapacity(processIdentities.count)
        var retainedKernelIdentities:
            [pid_t: BrowserProcessKernelIdentity] = [:]
        retainedKernelIdentities.reserveCapacity(
            processIdentities.count
        )
        var unreadableLiveProcessExists = false
        var riskSources: [String] = []
        var retainedBytes = 0
        for (pid, capturedIdentity) in processIdentities
            where pid != getpid()
        {
            guard !Task.isCancelled else { return .unavailable }
            guard let process = processArguments(
                pid: pid,
                reusing: &buffer
            ) else {
                if Self.isProcessAlive(pid),
                   Self.unreadableProcessCanUseNeAntikProfile(pid: pid, externalBrowser: browser)
                {
                    unreadableLiveProcessExists = true
                    if riskSources.count < 16 {
                        riskSources.append(
                            Self.executablePath(pid: pid) ??
                                "pid:\(pid):path-unavailable"
                        )
                    }
                }
                continue
            }
            guard Self.currentProcessIdentity(pid) ==
                    capturedIdentity
            else {
                if Self.isProcessAlive(pid),
                   Self.unreadableProcessCanUseNeAntikProfile(pid: pid, externalBrowser: browser)
                {
                    unreadableLiveProcessExists = true
                    if riskSources.count < 16 {
                        riskSources.append(
                            "identity-changed:" +
                                (Self.executablePath(pid: pid) ??
                                    "pid:\(pid):path-unavailable")
                        )
                    }
                }
                continue
            }
            let reduced = BrowserProcessInventory.reducedEntry(
                from: process, externalBrowser: browser
            )
            retainedBytes += reduced.entry.retainedByteCount
            guard retainedBytes <= Self.maximumRetainedInventoryBytes else {
                return .unavailable
            }
            processes[pid] = reduced.entry
            retainedKernelIdentities[pid] = capturedIdentity
            unreadableLiveProcessExists =
                unreadableLiveProcessExists ||
                reduced.unsafePathExists
            if reduced.unsafePathExists, riskSources.count < 16 {
                riskSources.append(
                    "unsafe-user-data-dir:" + process.executablePath
                )
            }
        }
        return BrowserProcessInventory(
            reducedProcesses: processes,
            kernelIdentities: retainedKernelIdentities,
            kernelIdentityRevalidator: { pid in
                Self.currentProcessIdentity(pid)
            },
            unreadableLiveProcessExists: unreadableLiveProcessExists,
            available: true,
            riskSources: riskSources,
            relayOwnerCodeValidator: { pid, path, generation in Self.isCurrentSignedRelayOwner(pid, path, generation) }
        )
    }

    /// Role text alone is never a restore exemption. Old/unsigned images
    /// remain conservative blockers; parent may legitimately be launchd.
    private static func isCurrentSignedRelayOwner(_ pid: pid_t, _ path: String, _ generation: BrowserProcessKernelIdentity) -> Bool {
        guard let ownExecutable = Bundle.main.executableURL, let identifier = Bundle.main.bundleIdentifier,
              ownExecutable.standardizedFileURL.path == path,
              let identity = ProxyRelaySocketOwnerInspector.processIdentity(pid),
              identity.generation == generation, identity.userID == geteuid(),
              let team = try? ProxyRelayExpectedCode.teamIdentifier(at: ownExecutable, expectedIdentifier: identifier),
              let pin = try? ProxyRelayExpectedCode.qualifiedPin(at: ownExecutable, expectedIdentifier: identifier, expectedTeamIdentifier: team)
        else { return false }
        return ProxyRelayLiveCodeVerifier.matches(processID: pid, expectedProcess: identity, expectedCode: pin) &&
            Self.currentProcessIdentity(pid) == generation
    }

    static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if let status = processStatus(pid), isZombieStatus(status) {
            return false
        }
        return Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    static func isZombieStatus(_ status: Int32) -> Bool {
        status == SZOMB
    }

    private static func processStatus(_ pid: pid_t) -> Int32? {
        var managementInformationBase = [
            CTL_KERN,
            KERN_PROC,
            KERN_PROC_PID,
            pid,
        ]
        var entry = kinfo_proc()
        var byteCount = MemoryLayout<kinfo_proc>.stride
        let result = managementInformationBase
            .withUnsafeMutableBufferPointer { base in
                withUnsafeMutableBytes(of: &entry) { bytes in
                    sysctl(
                        base.baseAddress,
                        u_int(base.count),
                        bytes.baseAddress,
                        &byteCount,
                        nil,
                        0
                    )
                }
            }
        guard result == 0,
              byteCount == MemoryLayout<kinfo_proc>.stride,
              entry.kp_proc.p_pid == pid
        else {
            return nil
        }
        return Int32(entry.kp_proc.p_stat)
    }

    static func executableCanUseNeAntikProfile(_ path: String) -> Bool {
        let normalized = URL(fileURLWithPath: path)
            .standardizedFileURL.path
            .lowercased()
        let embeddedRuntimeMarkers = [
            "neantik browser",
            "nevision browser",
        ]
        return embeddedRuntimeMarkers.contains {
            normalized.contains($0)
        }
    }

    private static func unreadableProcessCanUseNeAntikProfile(
        pid: pid_t, externalBrowser: ExternalBrowserKind?
    ) -> Bool {
        func isExternalBrowser(_ path: String) -> Bool {
            guard let externalBrowser else { return false }
            return path.lowercased().contains("/" + externalBrowser.applicationURL.lastPathComponent.lowercased() + "/")
        }
        guard let executablePath = executablePath(pid: pid) else {
            // Some hardened applications deny proc_pidpath. A valid live
            // kernel guest can still identify an unrelated signed executable.
            // Never trust app display names, argv[0], or filesystem code alone.
            guard let generation = currentProcessIdentity(pid),
                  let evidence = verifiedLiveExecutable(pid: pid, generation: generation)
            else { return true }
            return executableCanUseNeAntikProfile(evidence.path)
                || isExternalBrowser(evidence.path)
                || (externalBrowser.map { evidence.identifier.hasPrefix($0.bundleIdentifier) } ?? false)
                || BrowserProcessInventory.isManagerExecutable(evidence.path)
                || evidence.identifier.hasPrefix("app.neantik.")
                || evidence.identifier.hasPrefix("app.nevision.")
        }
        return executableCanUseNeAntikProfile(executablePath) || isExternalBrowser(executablePath)
            || BrowserProcessInventory.isManagerExecutable(executablePath)
    }

    struct LiveExecutableEvidence: Equatable {
        let path: String
        let identifier: String
        let cdHash: Data
    }

    /// A filesystem link alone is not a secure live identity (SecCode.h).
    /// Validate the kernel guest around each signing-info read, then repeat
    /// with a fresh guest. Missing, changed, or invalid evidence stays unknown.
    static func verifiedLiveExecutable(pid: pid_t, generation: BrowserProcessKernelIdentity) -> LiveExecutableEvidence? {
        guard pid > 0, currentProcessIdentity(pid) == generation else { return nil }
        var result: LiveExecutableEvidence?
        for _ in 0..<2 {
            var guest: SecCode?
            let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guest) == errSecSuccess,
                  let guest, SecCodeCheckValidity(guest, SecCSFlags(), nil) == errSecSuccess
            else { return nil }
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(guest, SecCSFlags(), &staticCode) == errSecSuccess,
                  let staticCode else { return nil }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
                  let fields = information as? [String: Any],
                  let identifier = fields[kSecCodeInfoIdentifier as String] as? String, !identifier.isEmpty,
                  let hash = fields[kSecCodeInfoUnique as String] as? Data, hash.count == 20,
                  let url = fields[kSecCodeInfoMainExecutable as String] as? URL,
                  url.isFileURL, url.path.hasPrefix("/"), url.path.utf8.count <= 4096,
                  SecCodeCheckValidity(guest, SecCSFlags(), nil) == errSecSuccess,
                  currentProcessIdentity(pid) == generation
            else { return nil }
            // Swift requires an explicit static-code translation. Bind its
            // reported CodeDirectory hash back to the live kernel guest.
            let hashText = hash.map { String(format: "%02x", $0) }.joined()
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString("cdhash H\"\(hashText)\"" as CFString, SecCSFlags(), &requirement) == errSecSuccess,
                  let requirement, SecCodeCheckValidity(guest, SecCSFlags(), requirement) == errSecSuccess,
                  currentProcessIdentity(pid) == generation else { return nil }
            let evidence = LiveExecutableEvidence(path: url.standardizedFileURL.path, identifier: identifier, cdHash: hash)
            guard result == nil || result == evidence else { return nil }
            result = evidence
        }
        return result
    }

    private static func executablePath(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4_096)
        let byteCount = proc_pidpath(
            pid,
            &buffer,
            UInt32(buffer.count)
        )
        guard byteCount > 0 else { return nil }
        return String(cString: buffer)
    }

    private func sameUserProcessIdentities()
        -> [pid_t: BrowserProcessKernelIdentity]?
    {
        sameUserProcessIdentitiesUsingSysctl() ??
            sameUserProcessIdentitiesUsingLibproc()
    }

    private func sameUserProcessIdentitiesUsingSysctl()
        -> [pid_t: BrowserProcessKernelIdentity]?
    {
        var managementInformationBase = [
            CTL_KERN,
            KERN_PROC,
            KERN_PROC_UID,
            Int32(getuid())
        ]
        var requiredBytes = 0
        guard managementInformationBase.withUnsafeMutableBufferPointer({
            sysctl(
                $0.baseAddress,
                u_int($0.count),
                nil,
                &requiredBytes,
                nil,
                0
            )
        }) == 0,
            requiredBytes > 0,
            requiredBytes <= Self.maximumProcessTableBytes
        else {
            return nil
        }

        let entrySize = MemoryLayout<kinfo_proc>.stride
        let requiredCount = requiredBytes / entrySize
        guard requiredCount <= Self.maximumProcessCount else {
            return nil
        }
        let capacity = min(
            requiredCount + 32,
            Self.maximumProcessCount
        )
        var entries = [kinfo_proc](
            repeating: kinfo_proc(),
            count: capacity
        )
        var actualBytes = entries.count * entrySize
        let readResult = managementInformationBase
            .withUnsafeMutableBufferPointer { base in
                entries.withUnsafeMutableBytes { bytes in
                    sysctl(
                        base.baseAddress,
                        u_int(base.count),
                        bytes.baseAddress,
                        &actualBytes,
                        nil,
                        0
                    )
                }
            }
        guard readResult == 0,
              actualBytes >= entrySize,
              actualBytes <= entries.count * entrySize,
              actualBytes.isMultiple(of: entrySize)
        else {
            return nil
        }
        var identities: [pid_t: BrowserProcessKernelIdentity] = [:]
        for entry in entries.prefix(actualBytes / entrySize) {
            let pid = entry.kp_proc.p_pid
            guard pid > 0 else { continue }
            identities[pid] = Self.kernelIdentity(for: entry)
        }
        guard identities[getpid()] != nil else {
            return nil
        }
        return identities
    }

    private func sameUserProcessIdentitiesUsingLibproc()
        -> [pid_t: BrowserProcessKernelIdentity]?
    {
        let requestedCount = Int(proc_listallpids(nil, 0))
        guard requestedCount > 0,
              requestedCount <= Self.maximumProcessCount
        else {
            return nil
        }
        let capacity = min(
            requestedCount + 32,
            Self.maximumProcessCount
        )
        var processIDs = [pid_t](repeating: 0, count: capacity)
        let actualCount = processIDs.withUnsafeMutableBytes { bytes in
            proc_listallpids(
                bytes.baseAddress,
                Int32(bytes.count)
            )
        }
        guard actualCount > 0,
              actualCount <= processIDs.count
        else {
            return nil
        }

        let userID = getuid()
        var identities: [pid_t: BrowserProcessKernelIdentity] = [:]
        for pid in processIDs.prefix(Int(actualCount)) where pid > 0 {
            guard let process = Self.libprocProcessIdentity(pid),
                  process.userID == userID
            else {
                continue
            }
            identities[pid] = process.identity
        }
        guard identities[getpid()] != nil else {
            return nil
        }
        return identities
    }

    static func currentProcessIdentity(
        _ pid: pid_t
    ) -> BrowserProcessKernelIdentity? {
        guard pid > 0 else { return nil }
        var managementInformationBase = [
            CTL_KERN,
            KERN_PROC,
            KERN_PROC_PID,
            pid
        ]
        var entry = kinfo_proc()
        var byteCount = MemoryLayout<kinfo_proc>.stride
        let result = managementInformationBase
            .withUnsafeMutableBufferPointer { base in
                withUnsafeMutableBytes(of: &entry) { bytes in
                    sysctl(
                        base.baseAddress,
                        u_int(base.count),
                        bytes.baseAddress,
                        &byteCount,
                        nil,
                        0
                    )
                }
            }
        if result == 0,
           byteCount == MemoryLayout<kinfo_proc>.stride,
           entry.kp_proc.p_pid == pid
        {
            return kernelIdentity(for: entry)
        }
        return libprocProcessIdentity(pid)?.identity
    }

    private static func libprocProcessIdentity(
        _ pid: pid_t
    ) -> (
        userID: uid_t,
        identity: BrowserProcessKernelIdentity
    )? {
        guard pid > 0 else { return nil }
        var information = proc_taskallinfo()
        let byteCount = withUnsafeMutableBytes(of: &information) { bytes in
            proc_pidinfo(
                pid,
                2, // PROC_PIDTASKALLINFO
                0,
                bytes.baseAddress,
                Int32(bytes.count)
            )
        }
        guard byteCount == MemoryLayout<proc_taskallinfo>.size else {
            return nil
        }
        return (
            userID: information.pbsd.pbi_uid,
            identity: BrowserProcessKernelIdentity(
                startSeconds: Int64(
                    information.pbsd.pbi_start_tvsec
                ),
                startMicroseconds: Int32(
                    truncatingIfNeeded:
                        information.pbsd.pbi_start_tvusec
                )
            )
        )
    }

    private static func kernelIdentity(
        for entry: kinfo_proc
    ) -> BrowserProcessKernelIdentity {
        BrowserProcessKernelIdentity(
            startSeconds: Int64(
                entry.kp_proc.p_starttime.tv_sec
            ),
            startMicroseconds: Int32(
                entry.kp_proc.p_starttime.tv_usec
            )
        )
    }

    private func processArgumentBufferCapacity() -> Int {
        var argumentMaximum = Int32()
        var argumentMaximumSize = MemoryLayout<Int32>.size
        guard sysctlbyname(
            "kern.argmax",
            &argumentMaximum,
            &argumentMaximumSize,
            nil,
            0
        ) == 0,
            argumentMaximum > MemoryLayout<Int32>.size
        else {
            return 1_048_576
        }
        return min(
            Int(argumentMaximum),
            Self.maximumProcessArgumentBytes
        )
    }

    func argumentsForExternalPID(_ pid: pid_t) -> BrowserProcessArguments? {
        guard pid > 0, let generation = Self.currentProcessIdentity(pid) else { return nil }
        var buffer = [UInt8](repeating: 0, count: processArgumentBufferCapacity())
        let arguments = processArguments(pid: pid, reusing: &buffer)
        guard Self.currentProcessIdentity(pid) == generation else { return nil }
        return arguments
    }

    private func processArguments(
        pid: pid_t,
        reusing buffer: inout [UInt8]
    ) -> BrowserProcessArguments? {
        Self.securelyScrub(&buffer)
        defer {
            Self.securelyScrub(&buffer)
        }
        var bufferSize = buffer.count
        var managementInformationBase = [
            CTL_KERN,
            KERN_PROCARGS2,
            pid
        ]
        let readResult = managementInformationBase
            .withUnsafeMutableBufferPointer { base in
                buffer.withUnsafeMutableBytes { bytes in
                    sysctl(
                        base.baseAddress,
                        u_int(base.count),
                        bytes.baseAddress,
                        &bufferSize,
                        nil,
                        0
                    )
                }
            }
        guard readResult == 0,
              bufferSize > MemoryLayout<Int32>.size,
              bufferSize <= buffer.count
        else {
            return nil
        }
        return BrowserProcessArgumentParser.decode(
            buffer,
            byteCount: bufferSize
        )
    }

    @inline(never)
    private static func securelyScrub(_ buffer: inout [UInt8]) {
        buffer.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                return
            }
            _ = Darwin.memset_s(
                baseAddress,
                bytes.count,
                0,
                bytes.count
            )
        }
    }
}
