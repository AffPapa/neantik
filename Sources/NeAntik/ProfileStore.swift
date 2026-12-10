import Combine
import Darwin
import Foundation

protocol ProfileCredentialCleanupRecoveryProviding: Error {
    var profileIDsRequiringCredentialCleanup: [UUID] { get }
}

private struct ProfileMetadataRejectionReceipt: Encodable {
    let schemaVersion = 1
    let kind = "profile-metadata-rejected-without-content"
    let rejectedByteCount: Int
}

@MainActor
final class ProfileStore: ObservableObject {
    /// Stores for the same canonical workspace share these admission gates.
    /// This closes the publication race between the detached writer and a
    /// second window/store instance that could otherwise mutate the same files.
    private static var importingRoots = Set<String>()
    private static var refreshingRoots = Set<String>()
    @Published private(set) var profiles: [BrowserProfile] = [] {
        didSet { profileListRevision &+= 1 }
    }
    @Published private(set) var organization = ProfileOrganizationState.empty {
        didSet { profileListRevision &+= 1 }
    }
    @Published private(set) var recoveryNotice: ProfileRecoveryNotice?
    @Published private(set) var metadataUndo: ProfileMetadataUndo?
    @Published var lastError: String?
    @Published var postCommitWarning: String?

    /// Monotonic cache key for derived profile-list indexes.
    ///
    /// This avoids comparing complete profile and organization payloads on
    /// every SwiftUI computed-property access. The published properties still
    /// drive rendering; this key only proves whether a cached index is current.
    private(set) var profileListRevision: UInt64 = 0

    lazy var managerLibrary = ManagerLibraryController(paths: paths)

    let paths: AppPaths
    private var storageIsAvailable = true
    private let requiresExistingProfileMetadata: Bool
    private var organizationStorageIsAvailable = true
    private let trashDirectory: (URL) throws -> URL
    private let restoreTrashedDirectory: (URL, URL) throws -> Void
    private let beforeDeleteMetadataPersist: () throws -> Void
    private let afterDeleteMetadataPersist: () throws -> Void
    private let updateAdmission: ApplicationUpdateAdmission
    private let beforeOrganizationPersist: () throws -> Void
    private let beforeBackgroundImportOrganizationPersist:
        @Sendable () throws -> Void

    init(
        paths: AppPaths = AppPaths(),
        updateAdmission: ApplicationUpdateAdmission? = nil,
        readOnlyMetadata: Bool = false,
        trashDirectory: ((URL) throws -> URL)? = nil,
        restoreTrashedDirectory: ((URL, URL) throws -> Void)? = nil,
        beforeDeleteMetadataPersist: @escaping () throws -> Void = {},
        afterDeleteMetadataPersist: @escaping () throws -> Void = {},
        beforeOrganizationPersist: @escaping () throws -> Void = {},
        beforeBackgroundImportOrganizationPersist:
            @escaping @Sendable () throws -> Void = {}
    ) {
        self.paths = paths
        self.requiresExistingProfileMetadata = readOnlyMetadata
        self.updateAdmission = updateAdmission ?? .shared
        self.trashDirectory =
            trashDirectory ?? Self.moveDirectoryToTrash
        self.restoreTrashedDirectory =
            restoreTrashedDirectory ?? Self.restoreDirectoryFromTrash
        self.beforeDeleteMetadataPersist = beforeDeleteMetadataPersist
        self.afterDeleteMetadataPersist = afterDeleteMetadataPersist
        self.beforeOrganizationPersist = beforeOrganizationPersist
        self.beforeBackgroundImportOrganizationPersist =
            beforeBackgroundImportOrganizationPersist
        if readOnlyMetadata {
            do {
                try paths.validatePrivateDirectory(paths.rootDirectory)
                try paths.withProfilesMetadataGuard(existingOnly: true) {
                    guard let bytes = try Self.boundedMetadata(paths.profilesFile) else { throw POSIXError(.ENOENT) }
                    let decoded = try Self.decodeProfiles(bytes)
                    let checked = try Self.normalizedForIsolation(decoded)
                    guard !checked.changed else { throw POSIXError(.EINVAL) }
                    let organizationBytes = try Self.boundedMetadata(paths.profileOrganizationFile)
                    let folders = try organizationBytes.map { try Self.decodeOrganization($0, knownProfileIDs: Set(decoded.map(\.id))) } ?? (state: ProfileOrganizationState.empty, changed: false)
                    guard !folders.changed else { throw POSIXError(.EINVAL) }
                    profiles = decoded
                    organization = folders.state
                }
            } catch {
                storageIsAvailable = false
                organizationStorageIsAvailable = false
                lastError = "Metadata unavailable. Open NeAntik to inspect recovery; read mode did not repair or replace files."
            }
            return
        }
        do {
            try paths.prepareBaseDirectories()
            try paths.withProfilesMetadataGuard {
                try paths.validatePrivateFile(paths.profilesFile)
                let load = try Self.readProfilesWithRecovery(
                    paths: paths
                )
                let normalized = try Self.normalizedForIsolation(
                    load.profiles
                )
                profiles = normalized.profiles
                if load.recovered {
                    recordRecoveryNotice(profileMetadataRecovered: true)
                }
                if FileManager.default.fileExists(
                    atPath: paths.profilesFile.path
                ) {
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o600],
                        ofItemAtPath: paths.profilesFile.path
                    )
                }
                if normalized.changed {
                    sortProfiles()
                    try persist()
                } else {
                    try ensureRecoverySnapshotIfNeeded()
                }
                lastError = load.warning ?? paths.migrationWarning

                do {
                    let organizationLoad = try Self
                        .readOrganizationWithRecovery(
                            paths: paths,
                            knownProfileIDs: Set(profiles.map(\.id))
                        )
                    organization = organizationLoad.state
                    if organizationLoad.recovered {
                        recordRecoveryNotice(folderMetadataRecovered: true)
                    }
                    if FileManager.default.fileExists(
                        atPath: paths.profileOrganizationFile.path
                    ) {
                        try FileManager.default.setAttributes(
                            [.posixPermissions: 0o600],
                            ofItemAtPath:
                                paths.profileOrganizationFile.path
                        )
                    }
                    if organizationLoad.changed {
                        try persistOrganization()
                    } else {
                        try ensureOrganizationRecoverySnapshotIfNeeded()
                    }
                    lastError = Self.joinWarnings(
                        lastError,
                        organizationLoad.warning
                    )
                } catch {
                    organizationStorageIsAvailable = false
                    organization = .empty
                    lastError = Self.joinWarnings(
                        lastError,
                        "Папки временно недоступны. Профили и данные браузеров не изменены. \(error.localizedDescription)"
                    )
                }
            }
        } catch {
            storageIsAvailable = false
            lastError = error.localizedDescription
            recordQAMetadataFailure(phase: "initial-load", error: error)
        }
        recordQAMetadataState(phase: "initial-load-complete")
    }

    var hasTrustedMetadata: Bool {
        storageIsAvailable
    }

    var hasTrustedOrganization: Bool {
        organizationStorageIsAvailable
    }

    private var externalMetadataStamp: String?
    private var metadataRefreshFailureWarning: String?

    /// Poll only inode/mtime/size; parsing runs off MainActor after a real change.
    /// Admission spans read and publication, preventing an older snapshot from
    /// replacing a local commit. Drafts retain their original revision.
    func refreshExternalMetadata(force: Bool = false) async throws {
        let activity = try updateAdmission.beginActivity()
        defer { updateAdmission.finishActivity(activity) }
        let rootKey = paths.rootDirectory.resolvingSymlinksInPath().path
        guard !Self.importingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path), !Self.refreshingRoots.contains(rootKey) else { return }
        let paths = paths
        let stamp: String
        do {
            stamp = try await Task.detached {
                try BrowserDataRestoreTransaction.requireNoPending(rootURL: paths.rootDirectory)
                return [paths.profilesFile, paths.profileOrganizationFile].map { url in
                    var info = stat()
                    guard lstat(url.path, &info) == 0 else { return "missing" }
                    return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
                }.joined(separator: "|")
            }.value
        } catch {
            // A fence can appear without changing metadata stamps. Preserve
            // cached rows, but withdraw admission and force the next real read.
            externalMetadataStamp = nil
            storageIsAvailable = false
            organizationStorageIsAvailable = false
            lastError = error is BrowserDataRestoreError ? error.localizedDescription :
                "Профили временно недоступны. Сохранённые данные не заменены. Повтори открытие приложения."
            metadataRefreshFailureWarning = lastError
            throw error
        }
        // Read-only consumers must revalidate the existing lock on each call:
        // its removal or replacement need not change either metadata stamp.
        guard force || requiresExistingProfileMetadata || stamp != externalMetadataStamp else { return }
        guard !Self.importingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path), !Self.refreshingRoots.contains(rootKey) else { return }
        let hadProfiles = !profiles.isEmpty
        let requiresExistingProfileMetadata = self.requiresExistingProfileMetadata
        let hadOrganization = organization != .empty
        Self.refreshingRoots.insert(rootKey)
        defer { Self.refreshingRoots.remove(rootKey) }
        let snapshot: ([BrowserProfile], Result<ProfileOrganizationState, Error>)
        do {
            snapshot = try await Task.detached {
                try paths.withProfilesMetadataGuard(existingOnly: requiresExistingProfileMetadata) {
                    let profileData = try Self.boundedMetadata(paths.profilesFile)
                    guard profileData != nil || (!hadProfiles && !requiresExistingProfileMetadata) else { throw POSIXError(.ENOENT) }
                    let decoded = try profileData.map(Self.decodeProfiles) ?? []
                    let normalized = try Self.normalizedForIsolation(decoded)
                    guard !normalized.changed else { throw POSIXError(.EINVAL) }
                    // Folder metadata has its own availability contract. A bad
                    // sidecar must not disable independently validated profiles.
                    let organization = Result<ProfileOrganizationState, Error> {
                        let organizationData = try Self.boundedMetadata(paths.profileOrganizationFile)
                        guard organizationData != nil || !hadOrganization else { throw POSIXError(.ENOENT) }
                        let decodedOrganization = try organizationData.map {
                            try Self.decodeOrganization($0, knownProfileIDs: Set(decoded.map(\.id)))
                        } ?? (state: ProfileOrganizationState.empty, changed: false)
                        guard !decodedOrganization.changed else { throw POSIXError(.EINVAL) }
                        return decodedOrganization.state
                    }
                    return (decoded, organization)
                }
            }.value
        } catch is ProfileMetadataBusyError {
            // Contention is not corrupted metadata. Retain last-good trust and
            // let the caller retry once the other transaction finishes.
            throw ProfileMetadataBusyError()
        } catch {
            // Preserve last-good UI data and prohibit writes until a trusted read.
            recordQAMetadataFailure(phase: "external-refresh", error: error)
            externalMetadataStamp = nil
            storageIsAvailable = false
            organizationStorageIsAvailable = false
            lastError = "Профили временно недоступны. Сохранённые данные не заменены. Проверь файлы данных и повтори открытие приложения."
            metadataRefreshFailureWarning = lastError
            throw error
        }
        if profiles != snapshot.0 { profiles = snapshot.0 }
        storageIsAvailable = true
        switch snapshot.1 {
        case .success(let refreshedOrganization):
            if organization != refreshedOrganization { organization = refreshedOrganization }
            organizationStorageIsAvailable = true
            externalMetadataStamp = stamp
            if let metadataRefreshFailureWarning, lastError == metadataRefreshFailureWarning { lastError = nil }
            metadataRefreshFailureWarning = nil
        case .failure(let error):
            organizationStorageIsAvailable = false
            lastError = "Папки временно недоступны. Профили и данные браузеров не изменены. Проверь файл папок и повтори открытие приложения."
            metadataRefreshFailureWarning = lastError
            throw error
        }
    }

    /// Private diagnostic for the disposable, explicitly qualified Dev bundle.
    /// Record only error category and numeric code; no profile content or path.
    private func recordQAMetadataState(phase: String, error: Error? = nil) {
        #if NEANTIK_WEBKIT_PROXY_QUALIFICATION
        guard Bundle.main.bundleIdentifier == NeAntikApplicationEnvironment.developmentBundleIdentifier,
              paths.rootDirectory.lastPathComponent.hasPrefix("neantik-") else { return }
        let nsError = error as NSError?
        let document: [String: Any] = [
            "phase": phase,
            "trusted": storageIsAvailable,
            "profileCount": profiles.count,
            "errorDomain": nsError?.domain ?? "none",
            "errorCode": nsError?.code ?? 0,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]) else { return }
        let destination = paths.rootDirectory.appendingPathComponent("qa-metadata-\(phase).json")
        try? data.write(to: destination, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        #endif
    }

    private func recordQAMetadataFailure(phase: String, error: Error) {
        recordQAMetadataState(phase: phase, error: error)
    }

    nonisolated private static func boundedMetadata(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size <= 64 * 1_024 * 1_024 else { throw POSIXError(.EFTYPE) }
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 64 * 1_024 * 1_024 + 1) ?? Data()
        guard bytes.count <= 64 * 1_024 * 1_024 else { throw POSIXError(.EFBIG) }
        return bytes
    }

    func profile(withID id: UUID?) -> BrowserProfile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    func folder(withID id: UUID?) -> ProfileFolder? {
        organization.folder(withID: id)
    }

    func folderID(forProfileID profileID: UUID) -> UUID? {
        organization.folderID(forProfileID: profileID)
    }

    @discardableResult
    func createFolder(
        named requestedName: String,
        at date: Date = Date(),
        expectedOrganizationRevision: UUID?? = nil
    ) throws -> ProfileFolder {
        try requireSynchronousMutationAdmission()
        guard let name = ProfileFolder.normalizedName(requestedName) else {
            throw ProfileOrganizationError.invalidFolderName
        }
        return try mutateOrganization(expectedRevision: expectedOrganizationRevision) { state in
            let key = ProfileFolder.comparisonKey(name)
            guard !state.folders.contains(where: {
                ProfileFolder.comparisonKey($0.name) == key
            }) else {
                throw ProfileOrganizationError.duplicateFolderName
            }
            var id = UUID()
            while state.folder(withID: id) != nil {
                id = UUID()
            }
            let folder = ProfileFolder(
                id: id,
                name: name,
                createdAt: date,
                updatedAt: date
            )
            state.addFolder(folder)
            return folder
        }
    }

    @discardableResult
    func renameFolder(
        withID folderID: UUID,
        to requestedName: String,
        at date: Date = Date(),
        expectedOrganizationRevision: UUID?? = nil
    ) throws -> ProfileFolder {
        try requireSynchronousMutationAdmission()
        guard let name = ProfileFolder.normalizedName(requestedName) else {
            throw ProfileOrganizationError.invalidFolderName
        }
        return try mutateOrganization(expectedRevision: expectedOrganizationRevision) { state in
            guard var folder = state.folder(withID: folderID) else {
                throw ProfileOrganizationError.folderNotFound
            }
            let key = ProfileFolder.comparisonKey(name)
            guard !state.folders.contains(where: {
                $0.id != folderID &&
                    ProfileFolder.comparisonKey($0.name) == key
            }) else {
                throw ProfileOrganizationError.duplicateFolderName
            }
            guard folder.name != name else { return folder }
            folder.name = name
            folder.updatedAt = date
            state.replaceFolder(folder)
            return folder
        }
    }

    @discardableResult
    func deleteFolder(withID folderID: UUID, expectedOrganizationRevision: UUID?? = nil) throws -> [UUID] {
        try requireSynchronousMutationAdmission()
        return try mutateOrganization(expectedRevision: expectedOrganizationRevision) { state in
            guard state.folder(withID: folderID) != nil else {
                throw ProfileOrganizationError.folderNotFound
            }
            return state.removeFolder(withID: folderID)
        }
    }

    func assignProfile(
        _ profileID: UUID,
        toFolderID folderID: UUID?
    ) throws {
        try assignProfiles([profileID], toFolderID: folderID)
    }

    func assignProfiles(
        _ requestedProfileIDs: [UUID],
        toFolderID folderID: UUID?,
        expectedOrganizationRevision: UUID?? = nil
    ) throws {
        try requireSynchronousMutationAdmission()
        let profileIDs = Set(requestedProfileIDs)
        try mutateOrganization(expectedRevision: expectedOrganizationRevision) { state in
            let knownProfileIDs = Set(profiles.map(\.id))
            guard profileIDs.isSubset(of: knownProfileIDs) else {
                throw ProfileOrganizationError.profileNotFound
            }
            for id in profileIDs { try requireNoDeletionTombstone(for: id) }
            if let folderID,
               state.folder(withID: folderID) == nil {
                throw ProfileOrganizationError.folderNotFound
            }
            state.assign(profileIDs: profileIDs, toFolderID: folderID)
        }
    }

    func moveProfileWithUndo(_ profile: BrowserProfile, toFolderID folderID: UUID?) throws {
        var before: BrowserProfile?
        var oldFolderID: UUID?
        try mutateOrganization { state in
            guard let current = profiles.first(where: { $0.id == profile.id }),
                  current.revision == profile.revision else { throw ProfileMetadataUndoConflict() }
            try requireNoDeletionTombstone(for: profile.id)
            if let folderID, state.folder(withID: folderID) == nil { throw ProfileOrganizationError.folderNotFound }
            oldFolderID = state.folderID(forProfileID: profile.id)
            guard oldFolderID != folderID else { return }
            before = current
            state.assign(profileIDs: [profile.id], toFolderID: folderID)
        }
        if let before {
            metadataUndo = ProfileMetadataUndo(before: before, after: before, folderID: oldFolderID,
                organizationRevision: organization.mutationRevision, folderOnly: true)
        }
    }

    func unfileProfile(_ profileID: UUID) throws {
        try assignProfile(profileID, toFolderID: nil)
    }

    func validateInsertionCapacity(
        forAdditionalProfileCount additionalCount: Int
    ) throws {
        try requireSynchronousMutationAdmission()
        guard additionalCount > 0 else {
            throw NeAntikError.invalidProfile
        }
        try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            try requireStorage()
            try Self.requireInsertionCapacity(
                existingCount: profiles.count,
                additionalCount: additionalCount
            )
        }
    }

    @discardableResult
    func upsert(_ profile: BrowserProfile) throws -> BrowserProfile {
        try upsert(profile, afterPersist: { _ in })
    }

    @discardableResult
    func upsert(
        _ profile: BrowserProfile,
        afterPersist: (BrowserProfile) throws -> Void
    ) throws -> BrowserProfile {
        try requireSynchronousMutationAdmission()
        postCommitWarning = nil
        return try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            let before = profiles.first(where: { $0.id == profile.id })
            let saved = try upsertAfterMetadataReload(
                profile,
                afterPersist: afterPersist
            )
            cleanupSessionAfterCommittedChange(before: before, after: saved)
            return saved
        }
    }

    /// Applies a narrow mutation to the latest persisted profile revision.
    ///
    /// UI actions such as pin/archive must use this instead of rebuilding a
    /// whole profile from a value captured before another window's edit.
    @discardableResult
    func mutateProfile(
        withID profileID: UUID,
        registerMetadataUndo: Bool = false,
        _ mutation: (inout BrowserProfile) throws -> Void
    ) throws -> BrowserProfile {
        try requireSynchronousMutationAdmission()
        postCommitWarning = nil
        return try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            guard var current = profiles.first(where: { $0.id == profileID })
            else {
                throw BrowserProfileDeletedError()
            }
            let before = current
            if registerMetadataUndo { try reloadLatestOrganizationForMutation() }
            let expectedRevision = current.revision
            try mutation(&current)
            guard current.id == profileID,
                  current.revision == expectedRevision
            else {
                throw NeAntikError.invalidProfile
            }
            let saved = try upsertAfterMetadataReload(current, afterPersist: { _ in })
            cleanupSessionAfterCommittedChange(before: before, after: saved)
            if registerMetadataUndo, ProfileMetadataUndo.onlyAllowedFieldsChanged(before: before, after: saved) {
                metadataUndo = ProfileMetadataUndo(before: before, after: saved,
                    folderID: organization.folderID(forProfileID: saved.id),
                    organizationRevision: organization.mutationRevision)
            }
            return saved
        }
    }

    /// Commits profile metadata, its folder assignment and a dependent
    /// credential mutation as one recoverable operation.
    ///
    /// A folder conflict is validated before profile metadata is written. If
    /// folder persistence or `afterPersist` fails, both metadata documents are
    /// restored and a newly created profile directory is removed.
    @discardableResult
    func upsert(
        _ profile: BrowserProfile,
        toFolderID folderID: UUID?,
        registerMetadataUndo: Bool = false,
        expectedOrganizationRevision: UUID?? = nil,
        afterPersist: (BrowserProfile) throws -> Void = { _ in }
    ) throws -> BrowserProfile {
        try requireSynchronousMutationAdmission()
        postCommitWarning = nil
        return try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            return try upsertWithFolderAfterMetadataReload(
                profile, toFolderID: folderID,
                registerMetadataUndo: registerMetadataUndo,
                expectedOrganizationRevision: expectedOrganizationRevision,
                afterPersist: afterPersist
            )
        }
    }

    /// Caller owns the metadata guard and has reloaded the profile document.
    /// Both ordinary saves and configuration copies share folder/credential rollback.
    private func upsertWithFolderAfterMetadataReload(
        _ profile: BrowserProfile,
        toFolderID folderID: UUID?,
        registerMetadataUndo: Bool = false,
        expectedOrganizationRevision: UUID?? = nil,
        afterPersist: (BrowserProfile) throws -> Void
    ) throws -> BrowserProfile {
        try requireOrganizationStorage()
        do {
            try reloadLatestOrganizationForMutation()
        } catch {
            organizationStorageIsAvailable = false
            organization = .empty
            lastError = Self.joinWarnings(
                lastError,
                "Папки временно недоступны. Профили и данные браузеров не изменены. \(error.localizedDescription)"
            )
            throw ProfileOrganizationError.storageUnavailable
        }
        if let folderID,
           organization.folder(withID: folderID) == nil {
            throw ProfileOrganizationError.folderNotFound
        }

        if let expectedOrganizationRevision,
           expectedOrganizationRevision != organization.mutationRevision {
            throw ProfileMetadataUndoConflict()
        }
        let previousProfiles = profiles
        let previousOrganization = organization
        var createdDirectory: OwnedProfileDirectory?
        let saved = try upsertAfterMetadataReload(
            profile,
            afterPersist: { _ in },
            createdDirectory: { createdDirectory = $0 }
        )
        let committedProfiles = profiles
        var committedOrganization = previousOrganization

        do {
            var nextOrganization = previousOrganization
            nextOrganization.assign(
                profileIDs: [saved.id],
                toFolderID: folderID
            )
            if nextOrganization != previousOrganization {
                organization = nextOrganization
                try persistOrganization()
                committedOrganization = organization
            }
            try afterPersist(saved)
        } catch {
            let operationError = error
            let createdDirectories = createdDirectory.map { [$0] } ?? []
            do {
                try rollbackCompoundMutation(
                    previousProfiles: previousProfiles,
                    committedProfiles: committedProfiles,
                    previousOrganization: previousOrganization,
                    committedOrganization: committedOrganization,
                    createdDirectories: createdDirectories,
                    credentialCleanupRecovery: operationError as?
                        any ProfileCredentialCleanupRecoveryProviding
                )
            } catch {
                throw ProfileSaveRollbackError(
                    operationError: operationError,
                    rollbackError: error
                )
            }
            throw operationError
        }
        if registerMetadataUndo,
           let before = previousProfiles.first(where: { $0.id == saved.id }),
           ProfileMetadataUndo.onlyAllowedFieldsChanged(before: before, after: saved) {
            metadataUndo = ProfileMetadataUndo(before: before, after: saved,
                folderID: previousOrganization.folderID(forProfileID: saved.id),
                organizationRevision: organization.mutationRevision)
        }
        cleanupSessionAfterCommittedChange(before: previousProfiles.first(where: { $0.id == saved.id }), after: saved)
        return saved
    }

    /// Metadata and credential rollback has already settled. A failed cleanup
    /// is a committed success with a warning, not an imaginary failed edit.
    private func cleanupSessionAfterCommittedChange(before: BrowserProfile?, after: BrowserProfile) {
        guard let before, before.id == after.id, before.engine == .webkit,
              before.startupMode == .restoreSession, after.startupMode == .startPage else { return }
        do { try WebKitSessionStore(paths: paths).discard(for: after.id) }
        catch {
            postCommitWarning = "Режим запуска сохранён. Прежний список вкладок не удалось удалить; он остаётся на диске, но восстановление отключено. При повторном включении NeAntik сначала потребует удалить этот список."
        }
    }

    @discardableResult
    func undoLastMetadataChange() throws -> BrowserProfile {
        guard let token = metadataUndo,
              var profile = profile(withID: token.profileID), profile.revision == token.revision
        else { throw ProfileMetadataUndoConflict() }
        if token.folderOnly {
            try mutateOrganization { state in
                guard state.mutationRevision == token.organizationRevision,
                      profiles.first(where: { $0.id == token.profileID })?.revision == token.revision
                else { throw ProfileMetadataUndoConflict() }
                try requireNoDeletionTombstone(for: token.profileID)
                if let folderID = token.folderID, state.folder(withID: folderID) == nil { throw ProfileOrganizationError.folderNotFound }
                state.assign(profileIDs: [token.profileID], toFolderID: token.folderID)
            }
            metadataUndo = nil
            return profile
        }
        profile.name = token.name; profile.tags = token.tags; profile.isArchived = token.isArchived
        let saved = try upsert(profile, toFolderID: token.folderID,
            expectedOrganizationRevision: .some(token.organizationRevision))
        metadataUndo = nil
        return saved
    }

    @discardableResult
    func insertNewProfiles(
        _ requestedProfiles: [BrowserProfile],
        afterPersist: ([BrowserProfile]) throws -> Void
    ) throws -> [BrowserProfile] {
        try insertNewProfiles(
            requestedProfiles,
            targetFolderID: nil,
            afterPersist: afterPersist
        )
    }

    @discardableResult
    func insertNewProfiles(
        _ requestedProfiles: [BrowserProfile],
        toFolderID folderID: UUID,
        afterPersist: ([BrowserProfile]) throws -> Void
    ) throws -> [BrowserProfile] {
        try insertNewProfiles(
            requestedProfiles,
            targetFolderID: folderID,
            afterPersist: afterPersist
        )
    }

    /// Bookmarks enter only a newly minted profile, never an existing identity
    /// or an open BrowserData tree. This operation does not start the browser.
    func createProfileFromBookmarks(name: String, document: BookmarkImportDocument) async throws -> BrowserProfile {
        let profile = BrowserProfile(name: name, startURL: "about:blank", fontPolicy: .systemV1, privacyPolicy: .balanced, proxy: nil)
        let inserted = try await insertImportedProfilesOffMainActor([profile], folderNames: [nil], initialBookmarks: [profile.id: document])
        guard inserted.count == 1, let saved = inserted.first else { throw NeAntikError.invalidProfile }
        return saved
    }

    /// Runs the import's complete metadata transaction away from the main
    /// actor. The synchronous mutation admission gate stays closed until the
    /// disk transaction finishes and its small in-memory publication occurs.
    @discardableResult
    func insertImportedProfilesOffMainActor(
        _ requestedProfiles: [BrowserProfile],
        folderNames: [String?],
        initialBookmarks: [UUID: BookmarkImportDocument] = [:]
    ) async throws -> [BrowserProfile] {
        let activity = try updateAdmission.beginActivity()
        defer { updateAdmission.finishActivity(activity) }
        guard !Self.importingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path), !Self.refreshingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path) else {
            throw ProfileMetadataMutationInProgressError()
        }
        guard storageIsAvailable else {
            throw ProfileStorageUnavailableError()
        }
        guard organizationStorageIsAvailable else {
            throw ProfileOrganizationError.storageUnavailable
        }
        let rootKey = paths.rootDirectory.resolvingSymlinksInPath().path
        Self.importingRoots.insert(rootKey)
        defer { Self.importingRoots.remove(rootKey) }

        let paths = self.paths
        let beforeOrganizationPersist =
            beforeBackgroundImportOrganizationPersist
        let worker = Task.detached(priority: .userInitiated) {
            try ProfileMetadataImportTransaction.run(
                paths: paths,
                requestedProfiles: requestedProfiles,
                folderNames: folderNames,
                initialBookmarks: initialBookmarks,
                beforeOrganizationPersist: beforeOrganizationPersist
            )
        }
        let result: ProfileMetadataImportResult
        do {
            result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        } catch {
            let importError = error
            let reconciliation = Task.detached(priority: .userInitiated) {
                try ProfileMetadataImportTransaction.reconcile(paths: paths)
            }
            do {
                let recoveredState = try await reconciliation.value
                profiles = recoveredState.profiles
                organization = recoveredState.organization
                if recoveredState.profileMetadataRecovered {
                    recordRecoveryNotice(profileMetadataRecovered: true)
                }
                if recoveredState.folderMetadataRecovered {
                    recordRecoveryNotice(folderMetadataRecovered: true)
                }
                lastError = Self.joinWarnings(
                    lastError,
                    recoveredState.warning
                )
            } catch {
                // A failed reload means the published snapshot can no longer
                // be trusted. Fail closed instead of leaving stale profiles
                // visible after recovery or normalization changed disk state.
                storageIsAvailable = false
                organizationStorageIsAvailable = false
                profiles = []
                organization = .empty
                lastError = Self.joinWarnings(
                    lastError,
                    "Локальные данные профилей требуют проверки. Импорт остановлен. \(error.localizedDescription)"
                )
            }
            throw importError
        }
        // No suspension after the worker completes: the gate prevents a
        // synchronous mutation from publishing a newer in-memory revision
        // while this transaction owns the on-disk metadata lock.
        profiles = result.profiles
        organization = result.organization
        if result.profileMetadataRecovered {
            recordRecoveryNotice(profileMetadataRecovered: true)
        }
        if result.folderMetadataRecovered {
            recordRecoveryNotice(folderMetadataRecovered: true)
        }
        lastError = Self.joinWarnings(lastError, result.warning)
        return result.insertedProfiles
    }

    private func insertNewProfiles(
        _ requestedProfiles: [BrowserProfile],
        targetFolderID: UUID?,
        afterPersist: ([BrowserProfile]) throws -> Void
    ) throws -> [BrowserProfile] {
        try OwnedProfileDirectory.requireDescriptorBudget(profileCount: requestedProfiles.count)
        try requireSynchronousMutationAdmission()
        return try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            try requireStorage()
            var previousOrganization: ProfileOrganizationState?
            if let targetFolderID {
                try requireOrganizationStorage()
                do {
                    try reloadLatestOrganizationForMutation()
                } catch {
                    organizationStorageIsAvailable = false
                    organization = .empty
                    lastError = Self.joinWarnings(
                        lastError,
                        "Папки временно недоступны. Профили и данные браузеров не изменены. \(error.localizedDescription)"
                    )
                    throw ProfileOrganizationError.storageUnavailable
                }
                guard organization.folder(withID: targetFolderID) != nil else {
                    throw ProfileOrganizationError.folderNotFound
                }
                previousOrganization = organization
            }
            guard !requestedProfiles.isEmpty else {
                throw NeAntikError.invalidProfile
            }

            let previousProfiles = profiles
            try Self.requireInsertionCapacity(
                existingCount: previousProfiles.count,
                additionalCount: requestedProfiles.count
            )
            let existingIDs = Set(previousProfiles.map(\.id))
            var requestedIDs = Set<UUID>()
            var prepared = requestedProfiles
            for index in prepared.indices {
                guard let normalizedProfile = prepared[index]
                    .normalizedForPersistence(),
                      !existingIDs.contains(prepared[index].id),
                      requestedIDs.insert(prepared[index].id).inserted,
                      prepared[index].revision == 0,
                      try paths.privateFileEntryKind(
                          paths.profileDeletionTombstone(
                              for: prepared[index].id
                          )
                      ) == .missing
                else {
                    throw NeAntikError.invalidProfile
                }
                prepared[index] = normalizedProfile
                prepared[index].updatedAt = Date()
                prepared[index].revision = 1
            }

            let normalized = try Self.normalizedForIsolation(
                previousProfiles + prepared
            ).profiles
            let inserted = Array(normalized.suffix(prepared.count))
            var createdDirectories: [OwnedProfileDirectory] = []
            do {
                for profile in inserted {
                    let directory = paths.profileDirectory(for: profile.id)
                    guard !FileManager.default.fileExists(
                        atPath: directory.path
                    ) else {
                        throw NeAntikError.invalidProfile
                    }
                    let owned = try OwnedProfileDirectory(paths: paths, profileID: profile.id)
                    createdDirectories.append(owned)
                    try owned.prepareBrowserData()
                }

                profiles = normalized
                sortProfiles()
                try persist()
            } catch {
                let operationError = error
                profiles = previousProfiles
                do { try removeNewProfileDirectories(createdDirectories) }
                catch { throw ProfileSaveRollbackError(operationError: operationError, rollbackError: error) }
                throw operationError
            }

            let persistedProfiles = profiles
            var committedOrganization = previousOrganization
            do {
                if let targetFolderID,
                   let previousOrganization {
                    var nextOrganization = previousOrganization
                    nextOrganization.assign(
                        profileIDs: Set(inserted.map(\.id)),
                        toFolderID: targetFolderID
                    )
                    if nextOrganization != previousOrganization {
                        organization = nextOrganization
                        try persistOrganization()
                        committedOrganization = organization
                    }
                }
                try afterPersist(inserted)
            } catch {
                let operationError = error
                if let previousOrganization {
                    do {
                        try rollbackCompoundMutation(
                            previousProfiles: previousProfiles,
                            committedProfiles: persistedProfiles,
                            previousOrganization: previousOrganization,
                            committedOrganization:
                                committedOrganization ?? previousOrganization,
                            createdDirectories: createdDirectories,
                            credentialCleanupRecovery: operationError as?
                                any ProfileCredentialCleanupRecoveryProviding
                        )
                    } catch {
                        throw ProfileSaveRollbackError(
                            operationError: operationError,
                            rollbackError: error
                        )
                    }
                    throw operationError
                }
                profiles = previousProfiles
                do {
                    try persist(synchronizeRecoverySnapshot: true)
                } catch {
                    profiles = persistedProfiles
                    throw ProfileSaveRollbackError(
                        operationError: operationError,
                        rollbackError: error
                    )
                }
                do {
                    try removeNewProfileDirectories(createdDirectories)
                    if let recovery = operationError as?
                        any ProfileCredentialCleanupRecoveryProviding
                    {
                        try authorizeCredentialCleanup(
                            for: recovery
                                .profileIDsRequiringCredentialCleanup
                        )
                    }
                } catch {
                    throw ProfileSaveRollbackError(
                        operationError: operationError,
                        rollbackError: error
                    )
                }
                throw operationError
            }
            return inserted
        }
    }

    /// Copy config under the same metadata lock as the source revision check.
    func duplicateProfile(_ original: BrowserProfile, name: String,
                          afterPersist: (BrowserProfile) throws -> Void = { _ in }) throws -> BrowserProfile {
        guard original.engine.isAvailableInBuild else {
            throw WebKitProfileError.unsupported("WebKit выключен в этой версии NeAntik. Профиль и его данные сохранены; используйте сборку с поддержкой WebKit, чтобы создать его копию.")
        }
        try requireSynchronousMutationAdmission()
        return try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            guard let current = profile(withID: original.id), current.revision == original.revision else {
                throw BrowserProfileRevisionConflictError(profileID: original.id)
            }
            try requireNoDeletionTombstone(for: current.id)
            let webKitFence = current.engine == .webkit ? try paths.acquireWebKitMetadataGuard(for: current.id) : nil
            defer { webKitFence?.release() }
            var copy = current.duplicated()
            copy.name = name
            // Read the source folder under the same guard as its revision.
            // A copy has a fresh identity; this never copies BrowserData.
            try requireOrganizationStorage()
            try reloadLatestOrganizationForMutation()
            let folderID = organization.folderID(forProfileID: current.id)
            return try upsertWithFolderAfterMetadataReload(
                copy, toFolderID: folderID, afterPersist: afterPersist
            )
        }
    }

    private func upsertAfterMetadataReload(
        _ profile: BrowserProfile,
        afterPersist: (BrowserProfile) throws -> Void,
        createdDirectory: ((OwnedProfileDirectory?) -> Void)? = nil
    ) throws -> BrowserProfile {
        try requireStorage()
        switch try paths.privateFileEntryKind(
            paths.profileDeletionTombstone(for: profile.id)
        ) {
        case .regular, .unsafe:
            throw BrowserProfileDeletedError()
        case .missing:
            break
        }
        let previousProfiles = profiles
        guard var value = profile.normalizedForPersistence() else {
            throw NeAntikError.invalidProfile
        }
        let current = profiles.first(where: { $0.id == value.id })
        // Separate from the process guard: callers may already hold that
        // guard for an ordinary stopped-profile command. Only launch metadata
        // bookkeeping bypasses this WebKit session fence.
        let webKitFence = current?.engine == .webkit ? try paths.acquireWebKitMetadataGuard(for: value.id) : nil
        defer { webKitFence?.release() }
        if let current {
            guard value.engine == current.engine,
                  value.webKitRuntimeGeneration == current.webKitRuntimeGeneration else {
                throw NeAntikError.invalidProfile
            }
            guard value.revision == current.revision else {
                throw BrowserProfileRevisionConflictError(
                    profileID: value.id
                )
            }
            value.revision = try Self.nextRevision(after: current.revision)
        } else {
            try Self.requireInsertionCapacity(
                existingCount: profiles.count,
                additionalCount: 1
            )
            guard value.revision == 0 else {
                throw BrowserProfileRevisionConflictError(
                    profileID: value.id
                )
            }
            value.revision = 1
        }
        if let current, current.engine == .webkit, current.startupMode == .startPage,
           value.startupMode == .restoreSession {
            // An old OFF snapshot is not eligible. Refuse before commit if it
            // cannot be cleared, so a failed opt-out never resurrects it.
            try WebKitSessionStore(paths: paths).discard(for: value.id)
        }
        value.updatedAt = Date()
        let usedSeeds = Set(
            profiles
                .filter { $0.id != value.id }
                .map { $0.identity.runtimeSeed }
        )
        let requestedSeed = value.identity.runtimeSeed
        if requestedSeed != value.identity.seed ||
            usedSeeds.contains(requestedSeed) {
            let replacementSeed = try usedSeeds.contains(requestedSeed)
                ? Self.nextAvailableSeed(
                        after: requestedSeed,
                        excluding: usedSeeds
                    )
                : requestedSeed
            guard let replacementIdentity =
                value.identity.replacingSeed(replacementSeed)
            else {
                throw BrowserIdentityAllocationError()
            }
            value.identity = replacementIdentity
        }
        if let current, current.privacyPolicy.retention != value.privacyPolicy.retention {
            // Storage lifetime is chosen only for a new, exclusively created root.
            throw EphemeralProfileStorageError()
        }
        if let current, current.privacyPolicy.retention == .ephemeral,
           current.privacyPolicy != value.privacyPolicy,
           try EphemeralProfileStorage.pending(paths: paths, profile: current) {
            throw EphemeralProfileStorageError()
        }
        let profileDirectory = paths.profileDirectory(for: value.id)
        let profileDirectoryExisted = FileManager.default.fileExists(
            atPath: profileDirectory.path
        )
        guard current != nil || !profileDirectoryExisted else { throw NeAntikError.invalidProfile }
        var owned: OwnedProfileDirectory?
        do {
            if profileDirectoryExisted {
                try paths.prepareProfileDirectories(for: value.id)
            } else {
                try OwnedProfileDirectory.requireDescriptorBudget(profileCount: 1)
                owned = try OwnedProfileDirectory(paths: paths, profileID: value.id)
                try owned!.prepareBrowserData(for: value)
            }
            createdDirectory?(owned)
        } catch {
            let operationError = error
            do { try owned?.removeEmptyOwnedDirectories() }
            catch { throw ProfileSaveRollbackError(operationError: operationError, rollbackError: error) }
            throw operationError
        }

        if let index = profiles.firstIndex(where: { $0.id == value.id }) {
            profiles[index] = value
        } else {
            profiles.append(value)
        }
        sortProfiles()
        do {
            try persist()
        } catch {
            let operationError = error
            profiles = previousProfiles
            do { try owned?.removeEmptyOwnedDirectories() }
            catch { throw ProfileSaveRollbackError(operationError: operationError, rollbackError: error) }
            throw operationError
        }
        let persistedProfiles = profiles
        do {
            try afterPersist(value)
        } catch {
            let operationError = error
            profiles = previousProfiles
            do {
                try persist(synchronizeRecoverySnapshot: true)
            } catch {
                // The first persist succeeded, so its state is the last
                // metadata known to be durable if the rollback cannot commit.
                profiles = persistedProfiles
                throw ProfileSaveRollbackError(
                    operationError: operationError,
                    rollbackError: error
                )
            }
            do { try owned?.removeEmptyOwnedDirectories() }
            catch { throw ProfileSaveRollbackError(operationError: operationError, rollbackError: error) }
            throw operationError
        }
        return value
    }

    @discardableResult
    func markLaunched(_ id: UUID) -> Bool {
        markLaunchedWithReceipt(id) != nil
    }

    /// A receipt is issued only after the launch timestamps are durable.
    /// Password-only edits can also advance revision; they cannot mint this proof.
    func markLaunchedWithReceipt(_ id: UUID) -> ProfileLaunchMetadataReceipt? {
        do { try updateAdmission.requireNewWork() }
        catch { lastError = error.localizedDescription; return nil }
        guard !Self.importingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path), !Self.refreshingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path) else {
            lastError = ProfileMetadataMutationInProgressError()
                .localizedDescription
            return nil
        }
        guard storageIsAvailable else {
            lastError = ProfileStorageUnavailableError().localizedDescription
            return nil
        }
        do {
            return try paths.withProfilesMetadataGuard {
                try reloadLatestProfilesForMutation()
                guard try paths.privateFileEntryKind(
                    paths.profileDeletionTombstone(for: id)
                ) == .missing,
                    let index = profiles.firstIndex(
                        where: { $0.id == id }
                    )
                else {
                    return nil
                }
                let previousProfiles = profiles
                let original = profiles[index]
                profiles[index].lastLaunchedAt = Date()
                profiles[index].updatedAt = Date()
                profiles[index].revision = try Self.nextRevision(
                    after: profiles[index].revision
                )
                do {
                    try persist()
                } catch {
                    profiles = previousProfiles
                    throw error
                }
                return ProfileLaunchMetadataReceipt(original: original, recorded: profiles[index])
            }
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func delete(
        _ profile: BrowserProfile,
        processManager: BrowserProcessManager
    ) throws {
        try requireSynchronousMutationAdmission()
        try delete(
            profile,
            processManager: processManager,
            afterCommit: { _ in }
        )
    }

    /// Publish intent, then durably remove launchable metadata before native
    /// dispatch. Older managers also re-read this list, so a pending deletion
    /// cannot launch an empty UUID store after a crash/downgrade.
    func prepareWebKitDeletion(profileID: UUID, expected: BrowserProfile?) throws -> WebKitProfileDeletionJournal.Record {
        try requireSynchronousMutationAdmission()
        return try paths.withProfilesMetadataGuard {
            try requireStorage()
            try reloadLatestProfilesForMutation()
            let journal = WebKitProfileDeletionJournal(paths: paths)
            let record: WebKitProfileDeletionJournal.Record
            if let current = profiles.first(where: { $0.id == profileID }) {
                guard current.engine == .webkit else { throw WebKitProfileDeletionError.wrongEngine }
                guard let expected, expected.id == profileID,
                      try WebKitProfileDeletionJournal.profileDigest(current) == WebKitProfileDeletionJournal.profileDigest(expected) else {
                    throw BrowserProfileRevisionConflictError(profileID: profileID)
                }
                record = try journal.prepare(current)
            } else {
                guard let existing = try journal.load(for: profileID) else { throw BrowserProfileDeletedError() }
                if let expected {
                    guard expected.id == profileID, try WebKitProfileDeletionJournal.profileDigest(expected) == existing.profileSHA256 else {
                        throw BrowserProfileRevisionConflictError(profileID: profileID)
                    }
                }
                record = existing // Prepared orphan still requires native removal.
            }
            try journal.validateProfileDirectory(record)
            try commitWebKitDeletionMetadata(profileID: profileID, journal: journal)
            return record
        }
    }

    /// No rollback to an empty "working" WebKit profile. Errors retain the
    /// native-complete journal and allow explicit finalization after restart.
    func finalizeWebKitDeletion(_ record: WebKitProfileDeletionJournal.Record) throws {
        try requireSynchronousMutationAdmission()
        try paths.withProfilesMetadataGuard {
            try requireStorage()
            try reloadLatestProfilesForMutation()
            let journal = WebKitProfileDeletionJournal(paths: paths)
            guard record.stage != .prepared, try journal.load(for: record.profileID) == record else { throw WebKitProfileDeletionError.changed }
            if let current = profiles.first(where: { $0.id == record.profileID }) {
                guard current.engine == .webkit, current.revision == record.revision,
                      try WebKitProfileDeletionJournal.profileDigest(current) == record.profileSHA256 else { throw WebKitProfileDeletionError.changed }
            }
            try journal.validateProfileDirectory(record)
            try WebKitSessionStore(paths: paths).discard(for: record.profileID)
            let directory = paths.profileDirectory(for: record.profileID)
            let retainedLocalFiles = try journal.retireProfileDirectory(record)
            guard try paths.privateFileEntryKind(directory) == .missing else { throw WebKitProfileDeletionError.interrupted }
            try commitWebKitDeletionMetadata(profileID: record.profileID, journal: journal)
            // Startup credential cleanup is admitted only after both metadata
            // snapshots durably exclude A. Before this point the journal alone
            // schedules recovery, without permitting secret cleanup.
            let marker = paths.profileCredentialCleanupMarker(for: record.profileID)
            switch try paths.privateFileEntryKind(marker) {
            case .missing: try paths.createPrivateFileExclusively(Data("keychain-cleanup-v1".utf8), at: marker)
            case .unsafe: throw WebKitProfileDeletionError.unsafeJournal
            case .regular:
                guard let identity = try paths.privateFileEntryIdentity(marker), identity.size <= 64,
                      try Data(contentsOf: marker) == Data("keychain-cleanup-v1".utf8) else { throw WebKitProfileDeletionError.unsafeJournal }
            }
            if record.stage == .dataRemoved { _ = try journal.advance(record, to: .metadataRemoved) }
            if retainedLocalFiles {
                postCommitWarning = "Данные сайтов WebKit удалены. Неожиданные локальные файлы сохранены в папке Profiles/.webkit-deleted-\(record.operationID.uuidString) внутри данных NeAntik. Они не удалялись автоматически."
            }
        }
        pruneOrganizationAfterProfileDeletion()
    }

    /// Preserve the actual disk commit boundary on failure. Restoring an old
    /// in-memory row after a successful write would show a launchable ghost.
    private func commitWebKitDeletionMetadata(profileID: UUID, journal: WebKitProfileDeletionJournal) throws {
        profiles.removeAll { $0.id == profileID }
        do {
            try beforeDeleteMetadataPersist()
            try persist(synchronizeRecoverySnapshot: true)
            try afterDeleteMetadataPersist()
            try journal.synchronizeMetadataFiles()
        } catch {
            do { try reloadLatestProfilesForMutation() }
            catch {
                storageIsAvailable = false
                lastError = "Не удалось прочитать состояние удаления. Сохрани папку данных NeAntik и повтори открытие приложения."
            }
            throw WebKitProfileDeletionError.interrupted
        }
    }

    private func requireNoDeletionTombstone(for id: UUID) throws {
        guard try paths.privateFileEntryKind(paths.profileDeletionTombstone(for: id)) == .missing else { throw BrowserProfileDeletedError() }
    }

    func delete(
        _ profile: BrowserProfile,
        processManager: BrowserProcessManager,
        afterCommit: (BrowserProfile) throws -> Void
    ) throws {
        try requireSynchronousMutationAdmission()
        try processManager.withVerifiedProfileDeletion(
            profileID: profile.id
        ) {
            try deleteAfterVerifiedPreflight(profile)
        }
        pruneOrganizationAfterProfileDeletion()
        do {
            try afterCommit(profile)
            try paths.removeCredentialCleanupMarker(for: profile.id)
        } catch {
            throw ProfileCredentialCleanupPendingError(
                cleanupError: error
            )
        }
    }

    private func pruneOrganizationAfterProfileDeletion() {
        guard organizationStorageIsAvailable else { return }
        do {
            // Reloading against the already-committed profiles revision drops
            // orphan assignments and persists the normalized sidecar. Folder
            // failure must never resurrect or block a deleted profile.
            try mutateOrganization { _ in () }
        } catch {
            lastError = Self.joinWarnings(
                lastError,
                "Профиль удалён, но список папок будет очищен при следующем безопасном чтении. \(error.localizedDescription)"
            )
        }
    }

    private func deleteAfterVerifiedPreflight(
        _ profile: BrowserProfile
    ) throws {
        try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            try deleteAfterMetadataReload(profile)
        }
    }

    private func deleteAfterMetadataReload(
        _ profile: BrowserProfile
    ) throws {
        try requireStorage()
        guard let current = profiles.first(where: { $0.id == profile.id }) else {
            throw BrowserProfileDeletedError()
        }
        guard current.engine == .chromium else { throw WebKitProfileError.unsupported("Удаление данных WebKit пока недоступно. Профиль можно убрать в архив.") }
        guard current.revision == profile.revision else {
            throw ProfileDeleteRevisionConflictError()
        }
        let previousProfiles = profiles
        let directory = paths.profileDirectory(for: profile.id)
        let tombstone = paths.profileDeletionTombstone(for: profile.id)
        do {
            try paths.createPrivateFileExclusively(
                Data("deleted-v1".utf8),
                at: tombstone
            )
        } catch where Self.isExistingPathError(error) {
            throw BrowserProfileDeletedError()
        }

        var trashedURL: URL?
        if FileManager.default.fileExists(atPath: directory.path) {
            do {
                trashedURL = try trashDirectory(directory)
            } catch {
                let originalStillExists =
                    FileManager.default.fileExists(
                        atPath: directory.path
                    )
                var rollbackError: Error?
                if originalStillExists {
                    do {
                        try removeDeletionTombstone(tombstone)
                    } catch {
                        rollbackError = error
                    }
                } else {
                    rollbackError = ProfileDirectoryRecoveryRequiredError()
                }
                throw ProfileDeleteRollbackError(
                    operationError: error,
                    rollbackError: rollbackError,
                    recoveryTrashURL: nil
                )
            }
        }
        profiles.removeAll { $0.id == profile.id }
        let deletedProfiles = profiles
        let cleanupMarker =
            paths.profileCredentialCleanupMarker(for: profile.id)
        do {
            try beforeDeleteMetadataPersist()
            try persist()
            try afterDeleteMetadataPersist()
            // Only a successfully committed deletion may authorize automatic
            // Keychain cleanup. A crash before this marker can leave an
            // orphaned secret, which is safer than deleting credentials for
            // BrowserData that may still be recoverable from the Trash.
            try paths.createPrivateFileExclusively(
                Data("keychain-cleanup-v1".utf8),
                at: cleanupMarker
            )
        } catch {
            let operationError = error
            do {
                try rollbackDeletion(
                    previousProfiles: previousProfiles,
                    directory: directory,
                    trashedURL: trashedURL,
                    tombstone: tombstone,
                    cleanupProfileID: profile.id
                )
            } catch {
                profiles = deletedProfiles
                throw ProfileDeleteRollbackError(
                    operationError: operationError,
                    rollbackError: error,
                    recoveryTrashURL: trashedURL
                )
            }
            throw operationError
        }
    }

    private func rollbackDeletion(
        previousProfiles: [BrowserProfile],
        directory: URL,
        trashedURL: URL?,
        tombstone: URL,
        cleanupProfileID: UUID
    ) throws {
        if let trashedURL {
            guard FileManager.default.fileExists(atPath: trashedURL.path),
                  !FileManager.default.fileExists(atPath: directory.path)
            else {
                throw ProfileDirectoryRecoveryRequiredError()
            }
            try restoreTrashedDirectory(trashedURL, directory)
            guard FileManager.default.fileExists(atPath: directory.path)
            else {
                throw ProfileDirectoryRecoveryRequiredError()
            }
        }
        profiles = previousProfiles
        try persist(synchronizeRecoverySnapshot: true)
        try removeDeletionTombstone(tombstone)
        try paths.removeCredentialCleanupMarker(
            for: cleanupProfileID
        )
    }

    private func removeDeletionTombstone(_ tombstone: URL) throws {
        switch try paths.privateFileEntryKind(tombstone) {
        case .missing:
            return
        case .unsafe:
            throw POSIXError(.EFTYPE)
        case .regular:
            try FileManager.default.removeItem(at: tombstone)
        }
    }

    private func removeNewProfileDirectories(
        _ directories: [OwnedProfileDirectory]
    ) throws {
        for directory in directories.reversed() {
            try directory.removeEmptyOwnedDirectories()
        }
    }

    private func rollbackCompoundMutation(
        previousProfiles: [BrowserProfile],
        committedProfiles: [BrowserProfile],
        previousOrganization: ProfileOrganizationState,
        committedOrganization: ProfileOrganizationState,
        createdDirectories: [OwnedProfileDirectory],
        credentialCleanupRecovery:
            (any ProfileCredentialCleanupRecoveryProviding)?
    ) throws {
        var firstRollbackError: Error?
        var profileRollbackSucceeded = false

        profiles = previousProfiles
        do {
            try persist(synchronizeRecoverySnapshot: true)
            profileRollbackSucceeded = true
        } catch {
            profiles = committedProfiles
            firstRollbackError = error
        }

        organization = previousOrganization
        do {
            try persistOrganization(synchronizeRecoverySnapshot: true)
        } catch {
            organization = committedOrganization
            if firstRollbackError == nil {
                firstRollbackError = error
            }
        }

        if profileRollbackSucceeded {
            do {
                try removeNewProfileDirectories(createdDirectories)
                if let credentialCleanupRecovery {
                    try authorizeCredentialCleanup(
                        for: credentialCleanupRecovery
                            .profileIDsRequiringCredentialCleanup
                    )
                }
            } catch {
                if firstRollbackError == nil {
                    firstRollbackError = error
                }
            }
        }

        if let firstRollbackError {
            throw firstRollbackError
        }
    }

    private func authorizeCredentialCleanup(
        for profileIDs: [UUID]
    ) throws {
        for profileID in Set(profileIDs) {
            guard !profiles.contains(where: { $0.id == profileID }),
                  try paths.privateFileEntryKind(
                      paths.profileDirectory(for: profileID)
                  ) == .missing
            else {
                throw NeAntikError.invalidProfile
            }

            let tombstone = paths.profileDeletionTombstone(for: profileID)
            switch try paths.privateFileEntryKind(tombstone) {
            case .missing:
                try paths.createPrivateFileExclusively(
                    Data("rolled-back-insert-v1".utf8),
                    at: tombstone
                )
            case .regular:
                break
            case .unsafe:
                throw POSIXError(.EFTYPE)
            }

            let marker = paths.profileCredentialCleanupMarker(for: profileID)
            switch try paths.privateFileEntryKind(marker) {
            case .missing:
                try paths.createPrivateFileExclusively(
                    Data("keychain-cleanup-v1".utf8),
                    at: marker
                )
            case .regular:
                break
            case .unsafe:
                throw POSIXError(.EFTYPE)
            }
        }
    }

    private func reloadLatestProfilesForMutation() throws {
        let load = try Self.readProfilesWithRecovery(paths: paths)
        if load.recovered {
            recordRecoveryNotice(profileMetadataRecovered: true)
        }
        let normalized = try Self.normalizedForIsolation(load.profiles)
        profiles = normalized.profiles
        sortProfiles()
        if normalized.changed {
            try persist()
        }
        if let warning = load.warning {
            lastError = warning
        }
    }

    private func mutateOrganization<Result>(
        expectedRevision: UUID?? = nil,
        _ mutation: (inout ProfileOrganizationState) throws -> Result
    ) throws -> Result {
        try requireStorage()
        try requireOrganizationStorage()
        // Fail before waiting on a worker-owned flock; UI mutations must not
        // interleave with the import's disk commit and state publication.
        try requireSynchronousMutationAdmission()
        return try paths.withProfilesMetadataGuard {
            try reloadLatestProfilesForMutation()
            do {
                try reloadLatestOrganizationForMutation()
            } catch {
                organizationStorageIsAvailable = false
                organization = .empty
                lastError = Self.joinWarnings(
                    lastError,
                    "Папки временно недоступны. Профили и данные браузеров не изменены. \(error.localizedDescription)"
                )
                throw ProfileOrganizationError.storageUnavailable
            }

            if let expectedRevision, organization.mutationRevision != expectedRevision {
                throw ProfileMetadataUndoConflict()
            }
            let previousOrganization = organization
            var nextOrganization = organization
            let result = try mutation(&nextOrganization)
            guard nextOrganization != previousOrganization else {
                return result
            }
            organization = nextOrganization
            do {
                try persistOrganization()
            } catch {
                organization = previousOrganization
                throw error
            }
            return result
        }
    }

    private func reloadLatestOrganizationForMutation() throws {
        let load = try Self.readOrganizationWithRecovery(
            paths: paths,
            knownProfileIDs: Set(profiles.map(\.id))
        )
        organization = load.state
        if load.recovered {
            recordRecoveryNotice(folderMetadataRecovered: true)
        }
        if load.changed {
            try persistOrganization()
        }
        if let warning = load.warning {
            lastError = Self.joinWarnings(lastError, warning)
        }
    }

    private func recordRecoveryNotice(
        profileMetadataRecovered: Bool = false,
        folderMetadataRecovered: Bool = false
    ) {
        let current = recoveryNotice
        let profilesRecovered =
            (current?.profileMetadataRecovered ?? false) ||
            profileMetadataRecovered
        let foldersRecovered =
            (current?.folderMetadataRecovered ?? false) ||
            folderMetadataRecovered
        guard profilesRecovered || foldersRecovered else { return }
        recoveryNotice = ProfileRecoveryNotice(
            profileMetadataRecovered: profilesRecovered,
            folderMetadataRecovered: foldersRecovered
        )
    }

    private static func moveDirectoryToTrash(_ directory: URL) throws -> URL {
        var resultingURL: NSURL?
        try FileManager.default.trashItem(
            at: directory,
            resultingItemURL: &resultingURL
        )
        guard let resultingURL = resultingURL as URL? else {
            throw ProfileTrashLocationUnavailableError()
        }
        return resultingURL
    }

    private static func restoreDirectoryFromTrash(
        _ trashedURL: URL,
        _ directory: URL
    ) throws {
        try FileManager.default.moveItem(
            at: trashedURL,
            to: directory
        )
    }

    private static func isExistingPathError(_ error: Error) -> Bool {
        if let posix = error as? POSIXError {
            return posix.code == .EEXIST
        }
        let nsError = error as NSError
        return nsError.domain == NSPOSIXErrorDomain &&
            nsError.code == Int(EEXIST)
    }

    private func sortProfiles() {
        profiles.sort(by: ProfileListProjection.areInIncreasingOrder)
    }

    private func persist(
        synchronizeRecoverySnapshot: Bool = false
    ) throws {
        try requireStorage()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try Self.encodeProfiles(profiles, encoder: encoder)
        let recoveryData = try Self.encodeRecoveryProfiles(
            profiles,
            encoder: encoder
        )
        if synchronizeRecoverySnapshot {
            try paths.writePrivateFile(
                recoveryData,
                to: paths.profilesBackupFile
            )
            try paths.writePrivateFile(data, to: paths.profilesFile)
            return
        }
        if FileManager.default.fileExists(atPath: paths.profilesFile.path) {
            try paths.validatePrivateFile(paths.profilesFile)
            let previousData = try Data(contentsOf: paths.profilesFile)
            let previousProfiles = try Self.decodeProfiles(previousData)
            let recoveryPreviousData = try Self.encodeRecoveryProfiles(
                previousProfiles,
                encoder: encoder
            )
            try paths.writePrivateFile(
                recoveryPreviousData,
                to: paths.profilesBackupFile
            )
        } else {
            try paths.writePrivateFile(
                recoveryData,
                to: paths.profilesBackupFile
            )
        }
        try paths.writePrivateFile(data, to: paths.profilesFile)
    }

    private func ensureRecoverySnapshotIfNeeded() throws {
        guard FileManager.default.fileExists(
            atPath: paths.profilesFile.path
        ) else {
            return
        }
        if FileManager.default.fileExists(
            atPath: paths.profilesBackupFile.path
        ) {
            try paths.validatePrivateFile(paths.profilesBackupFile)
            return
        }
        try paths.validatePrivateFile(paths.profilesFile)
        let data = try Data(contentsOf: paths.profilesFile)
        let profiles = try Self.decodeProfiles(data)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let recoveryData = try Self.encodeRecoveryProfiles(
            profiles,
            encoder: encoder
        )
        try paths.writePrivateFile(
            recoveryData,
            to: paths.profilesBackupFile
        )
    }

    private func persistOrganization(
        synchronizeRecoverySnapshot: Bool = false
    ) throws {
        try requireOrganizationStorage()
        try beforeOrganizationPersist()
        var next = organization
        next.mutationRevision = UUID()
        let data = try Self.encodeOrganization(next)
        if synchronizeRecoverySnapshot {
            try paths.writePrivateFile(
                data,
                to: paths.profileOrganizationBackupFile
            )
            try paths.writePrivateFile(
                data,
                to: paths.profileOrganizationFile
            )
            organization = next
            return
        }
        switch try paths.privateFileEntryKind(
            paths.profileOrganizationFile
        ) {
        case .regular:
            try paths.validatePrivateFile(paths.profileOrganizationFile)
            let previousData = try Data(
                contentsOf: paths.profileOrganizationFile
            )
            _ = try Self.decodeOrganization(
                previousData,
                knownProfileIDs: Set(profiles.map(\.id))
            )
            try paths.writePrivateFile(
                previousData,
                to: paths.profileOrganizationBackupFile
            )
        case .missing:
            try paths.writePrivateFile(
                try Self.encodeOrganization(.empty),
                to: paths.profileOrganizationBackupFile
            )
        case .unsafe:
            throw POSIXError(.EFTYPE)
        }
        try paths.writePrivateFile(data, to: paths.profileOrganizationFile)
        organization = next
    }

    private func ensureOrganizationRecoverySnapshotIfNeeded() throws {
        switch try paths.privateFileEntryKind(
            paths.profileOrganizationFile
        ) {
        case .missing:
            return
        case .unsafe:
            throw POSIXError(.EFTYPE)
        case .regular:
            break
        }

        switch try paths.privateFileEntryKind(
            paths.profileOrganizationBackupFile
        ) {
        case .regular:
            try paths.validatePrivateFile(
                paths.profileOrganizationBackupFile
            )
        case .missing:
            let data = try Data(contentsOf: paths.profileOrganizationFile)
            _ = try Self.decodeOrganization(
                data,
                knownProfileIDs: Set(profiles.map(\.id))
            )
            try paths.writePrivateFile(
                data,
                to: paths.profileOrganizationBackupFile
            )
        case .unsafe:
            throw POSIXError(.EFTYPE)
        }
    }

    private func requireStorage() throws {
        guard storageIsAvailable else {
            throw ProfileStorageUnavailableError()
        }
    }

    private func requireOrganizationStorage() throws {
        guard organizationStorageIsAvailable else {
            throw ProfileOrganizationError.storageUnavailable
        }
    }

    private func requireSynchronousMutationAdmission() throws {
        try updateAdmission.requireNewWork()
        guard !Self.importingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path), !Self.refreshingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path) else {
            throw ProfileMetadataMutationInProgressError()
        }
    }

    /// Reserve a launch while holding process -> metadata guards in that order.
    /// A captured UI value is never authority for a route after another writer
    /// changes its revision. Compare identity at the persisted ISO8601 precision.
    static func withValidatedLaunchSnapshot<Result>(
        _ expected: BrowserProfile, paths: AppPaths,
        operation: () throws -> Result
    ) throws -> Result {
        try ApplicationUpdateAdmission.shared.requireNewWork()
        guard !importingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path), !refreshingRoots.contains(paths.rootDirectory.resolvingSymlinksInPath().path) else {
            throw ProfileMetadataMutationInProgressError()
        }
        return try withPersistedLaunchSnapshot(expected, paths: paths, operation: operation)
    }

    /// Disk-only snapshot guard for relay activation on its executor. The
    /// metadata guard is held through the bounded commit acknowledgement so a
    /// concurrent writer cannot publish a new route between validation and
    /// activation. UI mutation admission remains in the MainActor wrapper.
    nonisolated static func withPersistedLaunchSnapshot<Result>(
        _ expected: BrowserProfile, paths: AppPaths, operation: () throws -> Result
    ) throws -> Result {
        return try paths.withProfilesMetadataGuard {
            let profiles = try readProfilesWithRecovery(paths: paths).profiles
            let normalized = try normalizedForIsolation(profiles)
            guard !normalized.changed else { throw ProfileStorageUnavailableError() }
            guard let current = profiles.first(where: { $0.id == expected.id }) else {
                throw BrowserProfileDeletedError()
            }
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let persistedExpectedIdentity = try decoder.decode(BrowserIdentity.self, from: encoder.encode(expected.identity))
            guard current.revision == expected.revision,
                  current.engine == expected.engine,
                  current.webKitRuntimeGeneration == expected.webKitRuntimeGeneration,
                  current.proxy == expected.proxy,
                  current.identity == persistedExpectedIdentity,
                  current.privacyPolicy == expected.privacyPolicy,
                  current.startURL == expected.startURL,
                  current.startupMode == expected.startupMode,
                  current.webKitMediaPolicy == expected.webKitMediaPolicy,
                  current.webKitBlockPeerConnections == expected.webKitBlockPeerConnections,
                  current.webKitRelayOnly == expected.webKitRelayOnly,
                  current.fontPolicy == expected.fontPolicy,
                  current.isArchived == expected.isArchived else {
                throw BrowserProfileRevisionConflictError(profileID: expected.id)
            }
            return try operation()
        }
    }

    func validateLaunchSnapshot(_ profile: BrowserProfile) throws {
        try updateAdmission.requireNewWork()
        try requireStorage()
        try Self.withValidatedLaunchSnapshot(profile, paths: paths) {}
    }

    nonisolated static func readProfiles(from url: URL) throws -> [BrowserProfile] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try decodeProfiles(Data(contentsOf: url))
    }

    /// The previous metadata snapshot exists for profile-list recovery. Notes
    /// remain in the active profiles.json, but are omitted from this recovery
    /// copy so an older note is not retained after an edit or clear operation.
    nonisolated static func encodeRecoveryProfiles(
        _ profiles: [BrowserProfile],
        encoder: JSONEncoder
    ) throws -> Data {
        let recoveryProfiles = profiles.map { profile in
            var profile = profile
            profile.note = ""
            return profile
        }
        return try encodeProfiles(recoveryProfiles, encoder: encoder)
    }

    /// Versioned envelopes prevent older managers from silently ignoring an
    /// engine/media/font policy. Ordinary Chromium workspaces keep array writes.
    nonisolated static func encodeProfiles(_ profiles: [BrowserProfile], encoder: JSONEncoder) throws -> Data {
        if profiles.contains(where: { $0.privacyPolicy != .legacy }) {
            return try encoder.encode(EngineProfilesDocument(schemaVersion: 7, profiles: profiles))
        }
        // Older Chromium-only releases preserve this envelope and refuse to
        // launch WebKit. An old manager that rewrites metadata may drop the
        // opt-in field, returning owned WebKit to its blocked default.
        if profiles.contains(where: { $0.webKitBlockPeerConnections || $0.webKitRelayOnly }) {
            return try encoder.encode(EngineProfilesDocument(schemaVersion: 6, profiles: profiles))
        }
        if profiles.contains(where: { $0.webKitRuntimeGeneration != .system }) {
            return try encoder.encode(EngineProfilesDocument(schemaVersion: 5, profiles: profiles))
        }
        if profiles.contains(where: { $0.fontPolicy != .native }) {
            return try encoder.encode(EngineProfilesDocument(schemaVersion: 4, profiles: profiles))
        }
        return try profiles.contains(where: { $0.engine == .webkit })
            ? encoder.encode(EngineProfilesDocument(schemaVersion: profiles.contains(where: { $0.webKitMediaPolicy == .deny }) ? 3 : 2, profiles: profiles))
            : encoder.encode(profiles)
    }

    nonisolated static func decodeProfiles(_ data: Data) throws -> [BrowserProfile] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if data.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }) == 0x7B {
            let document = try decoder.decode(LegacyProfilesDocument.self, from: data)
            guard (1...7).contains(document.schemaVersion),
                  (document.schemaVersion >= 6 || !document.profiles.contains(where: \.webKitRelayOnly)),
                  document.profiles.allSatisfy(WebKitPeerConnectionPolicy.validRelayPolicy),
                  (document.schemaVersion < 6 || WebKitPeerConnectionPolicy.hasExplicitProfilePolicies(in: data)),
                  (document.schemaVersion < 7 || BrowserPrivacyPolicy.hasExplicitProfilePolicies(in: data)),
                  (document.schemaVersion >= 7 || !document.profiles.contains(where: { $0.privacyPolicy != .legacy })),
                  (document.schemaVersion >= 2 || !document.profiles.contains(where: { $0.engine == .webkit })),
                  (document.schemaVersion >= 3 || !document.profiles.contains(where: { $0.webKitMediaPolicy == .deny })),
                  (document.schemaVersion >= 4 || !document.profiles.contains(where: { $0.fontPolicy != .native })),
                  (document.schemaVersion >= 5 || !document.profiles.contains(where: { $0.webKitRuntimeGeneration != .system })),
                  (document.schemaVersion >= 6 || !document.profiles.contains(where: { $0.webKitBlockPeerConnections })),
                  !document.profiles.contains(where: { $0.engine != .webkit && $0.webKitBlockPeerConnections }) else {
                throw UnsupportedProfilesSchemaError()
            }
            return document.profiles
        }
        let profiles = try decoder.decode([BrowserProfile].self, from: data)
        guard !profiles.contains(where: { $0.privacyPolicy != .legacy || $0.engine == .webkit || $0.fontPolicy != .native || $0.webKitRuntimeGeneration != .system || $0.webKitBlockPeerConnections || $0.webKitRelayOnly }) else { throw UnsupportedProfilesSchemaError() }
        return profiles
    }

    nonisolated static func readProfilesWithRecovery(
        paths: AppPaths
    ) throws -> (
        profiles: [BrowserProfile],
        warning: String?,
        recovered: Bool
    ) {
        try BrowserDataRestoreTransaction.requireNoPending(rootURL: paths.rootDirectory)
        try BrowserDataRestoreTransaction.purgeFinalizedPrivacyReceipts(
            paths: paths
        )
        // Every caller, including mutation reloads, must fail before reading if
        // another process replaced metadata with a symlink or non-regular
        // entry. The metadata guard coordinates NeAntik instances; this check
        // also protects against unrelated local path replacement.
        try paths.validatePrivateFile(paths.profilesFile)
        if try paths.privateFileEntryKind(paths.profilesFile) == .missing {
            switch try paths.privateFileEntryKind(paths.profilesBackupFile) {
            case .missing:
                return ([], nil, false)
            case .unsafe:
                throw POSIXError(.EFTYPE)
            case .regular:
                try paths.validatePrivateFile(paths.profilesBackupFile)
                let backupData = try Data(contentsOf: paths.profilesBackupFile)
                let recovered = try recoveryProfiles(from: backupData)
                let mainData = try encodeRecoveredProfiles(recovered)
                try writeRecoverySnapshot(recovered, paths: paths)
                try paths.writePrivateFile(mainData, to: paths.profilesFile)
                return (
                    recovered,
                    "Основной файл профилей отсутствовал. NeAntik восстановил предыдущую локальную версию; данные браузеров не изменялись.",
                    true
                )
            }
        }
        do {
            let profiles = try readProfiles(from: paths.profilesFile)
            // Preserve the existing recovery snapshot's metadata while
            // redacting only note text. Replace an undecodable snapshot from
            // the valid active file; preserve unsupported future schemas by
            // failing closed in the helper.
            try sanitizeRecoverySnapshot(
                paths: paths,
                fallbackProfiles: profiles
            )
            return (profiles, nil, false)
        } catch is DecodingError {
            try paths.validatePrivateFile(paths.profilesFile)
            try paths.validatePrivateFile(paths.profilesBackupFile)
            let backupData = try Data(contentsOf: paths.profilesBackupFile)
            let recovered = try recoveryProfiles(from: backupData)
            let rejectedData = try Data(contentsOf: paths.profilesFile)
            let rejectedURL = paths.profilesRecoveryDirectory
                .appendingPathComponent(
                    "profiles-rejected-\(UUID().uuidString).json"
                )
            let receipt = ProfileMetadataRejectionReceipt(
                rejectedByteCount: rejectedData.count
            )
            let receiptEncoder = JSONEncoder()
            receiptEncoder.outputFormatting = [.sortedKeys]
            try writeRecoverySnapshot(recovered, paths: paths)
            try paths.writePrivateFile(
                try receiptEncoder.encode(receipt),
                to: rejectedURL
            )
            try paths.writePrivateFile(
                try encodeRecoveredProfiles(recovered),
                to: paths.profilesFile
            )
            return (
                recovered,
                "Повреждённый файл профилей не сохранён, поскольку мог содержать заметки. В папке Recovery записана только безопасная запись диагностики; NeAntik восстановил предыдущую версию без старых заметок. Данные браузеров не изменялись.",
                true
            )
        }
    }

    nonisolated private static func recoveryProfiles(
        from data: Data
    ) throws -> [BrowserProfile] {
        try decodeProfiles(data).map { profile in
            var profile = profile
            profile.note = ""
            return profile
        }
    }

    nonisolated private static func encodeRecoveredProfiles(
        _ profiles: [BrowserProfile]
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encodeRecoveryProfiles(profiles, encoder: encoder)
    }

    nonisolated private static func writeRecoverySnapshot(
        _ profiles: [BrowserProfile],
        paths: AppPaths
    ) throws {
        let recoveryData = try encodeRecoveredProfiles(profiles)
        switch try paths.privateFileEntryKind(paths.profilesBackupFile) {
        case .unsafe:
            throw POSIXError(.EFTYPE)
        case .missing:
            try paths.writePrivateFile(
                recoveryData,
                to: paths.profilesBackupFile
            )
        case .regular:
            try paths.validatePrivateFile(paths.profilesBackupFile)
            guard try Data(contentsOf: paths.profilesBackupFile) != recoveryData
            else { return }
            try paths.writePrivateFile(
                recoveryData,
                to: paths.profilesBackupFile
            )
        }
    }

    nonisolated private static func sanitizeRecoverySnapshot(
        paths: AppPaths,
        fallbackProfiles: [BrowserProfile]
    ) throws {
        switch try paths.privateFileEntryKind(paths.profilesBackupFile) {
        case .unsafe:
            throw POSIXError(.EFTYPE)
        case .missing:
            try writeRecoverySnapshot(fallbackProfiles, paths: paths)
        case .regular:
            try paths.validatePrivateFile(paths.profilesBackupFile)
            let existingData = try Data(contentsOf: paths.profilesBackupFile)
            let previousProfiles: [BrowserProfile]
            do {
                previousProfiles = try decodeProfiles(existingData)
            } catch is DecodingError {
                // The valid active metadata is the only remaining recovery
                // source when this automatic snapshot cannot be decoded.
                try writeRecoverySnapshot(fallbackProfiles, paths: paths)
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let redactedData = try encodeRecoveryProfiles(
                previousProfiles,
                encoder: encoder
            )
            guard existingData != redactedData else { return }
            try paths.writePrivateFile(
                redactedData,
                to: paths.profilesBackupFile
            )
        }
    }

    nonisolated static func readOrganizationWithRecovery(
        paths: AppPaths,
        knownProfileIDs: Set<UUID>
    ) throws -> ProfileOrganizationLoad {
        switch try paths.privateFileEntryKind(
            paths.profileOrganizationFile
        ) {
        case .missing:
            switch try paths.privateFileEntryKind(
                paths.profileOrganizationBackupFile
            ) {
            case .missing:
                return ProfileOrganizationLoad(
                    state: .empty,
                    changed: false,
                    warning: nil,
                    recovered: false
                )
            case .unsafe:
                throw POSIXError(.EFTYPE)
            case .regular:
                try paths.validatePrivateFile(paths.profileOrganizationBackupFile)
                let backupData = try Data(
                    contentsOf: paths.profileOrganizationBackupFile
                )
                let recovered = try decodeOrganization(
                    backupData,
                    knownProfileIDs: knownProfileIDs
                )
                try paths.writePrivateFile(
                    backupData,
                    to: paths.profileOrganizationFile
                )
                return ProfileOrganizationLoad(
                    state: recovered.state,
                    changed: recovered.changed,
                    warning: "Основной файл папок отсутствовал. NeAntik восстановил предыдущую организацию; профили и данные браузеров не изменялись.",
                    recovered: true
                )
            }
        case .unsafe:
            throw POSIXError(.EFTYPE)
        case .regular:
            break
        }

        let currentData = try Data(
            contentsOf: paths.profileOrganizationFile
        )
        do {
            let decoded = try decodeOrganization(
                currentData,
                knownProfileIDs: knownProfileIDs
            )
            return ProfileOrganizationLoad(
                state: decoded.state,
                changed: decoded.changed,
                warning: nil,
                recovered: false
            )
        } catch ProfileOrganizationDocumentError.unsupportedSchema {
            // A newer document is not corruption. Never downgrade it from backup.
            throw ProfileOrganizationDocumentError.unsupportedSchema
        } catch let currentError {
            switch try paths.privateFileEntryKind(
                paths.profileOrganizationBackupFile
            ) {
            case .missing:
                throw currentError
            case .unsafe:
                throw POSIXError(.EFTYPE)
            case .regular:
                break
            }

            let backupData = try Data(
                contentsOf: paths.profileOrganizationBackupFile
            )
            let recovered = try decodeOrganization(
                backupData,
                knownProfileIDs: knownProfileIDs
            )
            let rejectedURL = paths.profilesRecoveryDirectory
                .appendingPathComponent(
                    "profile-organization-rejected-\(UUID().uuidString).json"
                )
            try paths.writePrivateFile(currentData, to: rejectedURL)
            try paths.writePrivateFile(
                backupData,
                to: paths.profileOrganizationFile
            )
            return ProfileOrganizationLoad(
                state: recovered.state,
                changed: recovered.changed,
                warning:
                    "Повреждённый файл папок сохранён в Recovery. NeAntik восстановил предыдущую организацию; профили и данные браузеров не изменялись.",
                recovered: true
            )
        }
    }

    nonisolated static func encodeOrganization(
        _ state: ProfileOrganizationState
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [
            .prettyPrinted,
            .sortedKeys,
            .withoutEscapingSlashes
        ]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(ProfileOrganizationDocument(state: state))
    }

    nonisolated static func decodeOrganization(
        _ data: Data,
        knownProfileIDs: Set<UUID>
    ) throws -> (state: ProfileOrganizationState, changed: Bool) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            ProfileOrganizationDocument.self,
            from: data
        )
        return try document.validatedState(
            knownProfileIDs: knownProfileIDs
        )
    }

    private static func joinWarnings(
        _ first: String?,
        _ second: String?
    ) -> String? {
        switch (first, second) {
        case let (first?, second?):
            return first == second ? first : first + "\n" + second
        case let (first?, nil):
            return first
        case let (nil, second?):
            return second
        case (nil, nil):
            return nil
        }
    }

    nonisolated static func normalizedForIsolation(
        _ profiles: [BrowserProfile]
    ) throws -> (profiles: [BrowserProfile], changed: Bool) {
        guard profiles.count <= ProfileStorageLimits.maximumProfileCount else {
            throw NeAntikError.profileLimitReached
        }
        var values = profiles
        var usedIDs = Set<UUID>()
        var usedSeeds = Set<UInt32>()
        var changed = false

        for index in values.indices {
            if !usedIDs.insert(values[index].id).inserted {
                var replacementID = UUID()
                while usedIDs.contains(replacementID) {
                    replacementID = UUID()
                }
                values[index].id = replacementID
                usedIDs.insert(replacementID)
                changed = true
            }

            let identity = values[index].identity
            let requestedSeed = identity.runtimeSeed
            let replacementSeed = usedSeeds.contains(requestedSeed)
                ? try nextAvailableSeed(
                    after: requestedSeed,
                    excluding: usedSeeds
                )
                : requestedSeed
            if replacementSeed != identity.seed {
                guard let replacementIdentity =
                    identity.replacingSeed(replacementSeed)
                else {
                    throw BrowserIdentityAllocationError()
                }
                values[index].identity = replacementIdentity
                changed = true
            }
            usedSeeds.insert(replacementSeed)
        }
        return (values, changed)
    }

    nonisolated static func requireInsertionCapacity(
        existingCount: Int,
        additionalCount: Int
    ) throws {
        let maximum = ProfileStorageLimits.maximumProfileCount
        guard existingCount >= 0,
              existingCount <= maximum,
              additionalCount >= 0,
              additionalCount <= maximum - existingCount
        else {
            throw NeAntikError.profileLimitReached
        }
    }

    nonisolated static func nextAvailableSeed(
        after seed: UInt32,
        excluding usedSeeds: Set<UInt32>
    ) throws -> UInt32 {
        let tupleCount = UInt32(BrowserIdentityCatalog.tupleIDs.count)
        let residue = seed % tupleCount
        let firstSeed = residue == 0 ? tupleCount : residue
        var candidate =
            seed <= BrowserIdentity.maximumRuntimeSeed - tupleCount
                ? seed + tupleCount
                : firstSeed
        while candidate != seed {
            if !usedSeeds.contains(candidate) {
                return candidate
            }
            candidate =
                candidate <=
                    BrowserIdentity.maximumRuntimeSeed - tupleCount
                    ? candidate + tupleCount
                    : firstSeed
        }
        throw BrowserIdentityAllocationError()
    }

    private static func nextRevision(after revision: UInt64) throws -> UInt64 {
        guard revision < UInt64.max else {
            throw BrowserProfileRevisionExhaustedError()
        }
        return revision + 1
    }
}

struct ProfileOrganizationLoad: Sendable {
    let state: ProfileOrganizationState
    let changed: Bool
    let warning: String?
    let recovered: Bool
}

/// Older NeAntik installations stored the same profile records in a v1
/// envelope. Keep reading it so an upgrade never turns valid user profiles
/// into an apparent empty workspace. Explicit engine/media/font policies use
/// versioned envelopes so old managers refuse rather than ignore them.
private struct LegacyProfilesDocument: Decodable {
    let schemaVersion: Int
    let profiles: [BrowserProfile]

    private enum CodingKeys: String, CodingKey { case schemaVersion, profiles }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        // Check the contract before interpreting an unknown payload shape.
        guard (1...7).contains(schemaVersion) else { throw UnsupportedProfilesSchemaError() }
        profiles = try values.decode([BrowserProfile].self, forKey: .profiles)
    }
}

private struct UnsupportedProfilesSchemaError: LocalizedError {
    var errorDescription: String? {
        NSLocalizedString("userError.020", tableName: "Errors", bundle: .main, value: "Версия файла профилей не поддерживается. Данные не изменены. Открой их в совместимой версии NeAntik или обратись в поддержку.", comment: "")
    }
}

private struct BrowserIdentityAllocationError: LocalizedError {
    var errorDescription: String? {
        NSLocalizedString("userError.021", tableName: "Errors", bundle: .main, value: "Не удалось создать отдельный идентификатор профиля. Удали ненужный профиль или обратись в поддержку; существующие данные не изменены.", comment: "")
    }
}

struct BrowserProfileRevisionConflictError: LocalizedError, Equatable {
    let profileID: UUID

    var errorDescription: String? {
        NSLocalizedString("userError.022", tableName: "Errors", bundle: .main, value: "Профиль изменился в другом окне. Твои изменения не сохранены; открой редактор заново, чтобы не перезаписать более новую версию.", comment: "")
    }
}

struct ProfileDeleteRevisionConflictError: LocalizedError, Equatable {
    var errorDescription: String? {
        NSLocalizedString("userError.023", tableName: "Errors", bundle: .main, value: "Профиль изменился в другом окне. Удаление отменено; проверь текущие данные и повтори действие.", comment: "")
    }
}

private struct BrowserProfileRevisionExhaustedError: LocalizedError {
    var errorDescription: String? {
        NSLocalizedString("userError.024", tableName: "Errors", bundle: .main, value: "Профиль достиг предельной версии и не был изменён.", comment: "")
    }
}

struct ProfileSaveRollbackError: LocalizedError {
    let operationError: Error
    let rollbackError: Error

    var errorDescription: String? {
        // Both nested file-system errors can disclose private paths. The
        // detailed values remain available to the private debugger while the
        // user-facing error stays safe and actionable.
        NSLocalizedString("userError.025", tableName: "Errors", bundle: .main, value: "Не удалось сохранить профиль, а откат старых метаданных тоже не ", comment: "") +
        NSLocalizedString("userError.026", tableName: "Errors", bundle: .main, value: "прошёл. Состояние профилей не подтверждено; проверь список профилей ", comment: "") +
            NSLocalizedString("userError.027", tableName: "Errors", bundle: .main, value: "и папок перед повтором операции.", comment: "")
    }
}

struct ProfileDeleteRollbackError: LocalizedError {
    let operationError: Error
    let rollbackError: Error?
    let recoveryTrashURL: URL?

    var errorDescription: String? {
        if rollbackError != nil {
            return NSLocalizedString("userError.028", tableName: "Errors", bundle: .main, value: "Не удалось завершить удаление и автоматически восстановить папку данных профиля. Запуск профиля заблокирован. Проверь Корзину macOS или обратись в поддержку; данные не очищались безвозвратно.", comment: "")
        }
        return NSLocalizedString("userError.029", tableName: "Errors", bundle: .main, value: "Не удалось удалить профиль. Данные профиля не изменены.", comment: "")
    }
}

struct ProfileCredentialCleanupPendingError: LocalizedError {
    let cleanupError: Error

    var errorDescription: String? {
        NSLocalizedString("userError.030", tableName: "Errors", bundle: .main, value: "Профиль и его данные уже удалены. Не удалось полностью очистить пароль прокси из Связки ключей; повторный запуск профиля заблокирован. NeAntik безопасно повторит очистку при следующем запуске.", comment: "")
    }
}

private struct ProfileTrashLocationUnavailableError: LocalizedError {
    var errorDescription: String? {
        NSLocalizedString("userError.031", tableName: "Errors", bundle: .main, value: "macOS переместила папку данных профиля, но не сообщила её новое расположение.", comment: "")
    }
}

private struct ProfileDirectoryRecoveryRequiredError: LocalizedError {
    var errorDescription: String? {
        NSLocalizedString("userError.032", tableName: "Errors", bundle: .main, value: "Не удалось подтвердить или восстановить папку данных профиля из Корзины macOS.", comment: "")
    }
}

private struct ProfileStorageUnavailableError: LocalizedError {
    var errorDescription: String? {
        NSLocalizedString("userError.033", tableName: "Errors", bundle: .main, value: "Не удалось загрузить профили. NeAntik не изменит повреждённое хранилище. Перезапусти приложение. Если ошибка повторится, скопируй сведения об ошибке и обратись в поддержку.", comment: "")
    }
}

private struct EngineProfilesDocument: Encodable {
    let schemaVersion: Int
    let profiles: [BrowserProfile]
}

struct ProfileLaunchMetadataReceipt: Sendable {
    let original: BrowserProfile
    let recorded: BrowserProfile

    fileprivate init(original: BrowserProfile, recorded: BrowserProfile) {
        self.original = original
        self.recorded = recorded
    }
}
