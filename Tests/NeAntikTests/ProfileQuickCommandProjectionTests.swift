import Foundation
import Testing
@testable import NeAntik

struct ProfileQuickCommandProjectionTests {
    @Test func searchesNameTagsNoteAndFolderWithMainListFolding() {
        let folder = ProfileFolder(name: "Café team")
        let byName = BrowserProfile(name: "Alpha")
        let byTag = BrowserProfile(name: "Beta", tags: ["Finance"])
        let byNote = BrowserProfile(name: "Gamma", note: "Quarterly review")
        let byFolder = BrowserProfile(name: "Delta")
        let profiles = [byName, byTag, byNote, byFolder]
        let organization = ProfileOrganizationState(
            folders: [folder], assignmentsByProfileID: [byFolder.id: folder.id]
        )
        #expect(ProfileQuickCommandProjection.matching(profiles, search: "alpha", organization: organization).map(\.id) == [byName.id])
        #expect(ProfileQuickCommandProjection.matching(profiles, search: "FINANCE", organization: organization).map(\.id) == [byTag.id])
        #expect(ProfileQuickCommandProjection.matching(profiles, search: "review", organization: organization).map(\.id) == [byNote.id])
        #expect(ProfileQuickCommandProjection.matching(profiles, search: "cafe", organization: organization).map(\.id) == [byFolder.id])
    }

    @Test func indexedPaletteMatchesLegacyAcrossMetadataAndArchivedProfiles() {
        let folder = ProfileFolder(name: "Café team")
        let byName = BrowserProfile(name: "Alpha profile")
        let byTag = BrowserProfile(name: "Beta", tags: ["Finance"])
        let byNote = BrowserProfile(name: "Gamma", note: "Quarterly review")
        let byFolder = BrowserProfile(name: "Delta")
        let archived = BrowserProfile(
            name: "Alpha archive",
            note: "Archived review",
            isArchived: true
        )
        let profiles = [byName, byTag, byNote, byFolder, archived]
        let organization = ProfileOrganizationState(
            folders: [folder],
            assignmentsByProfileID: [byFolder.id: folder.id]
        )
        let index = ProfileListIndex(
            profiles: profiles,
            organization: organization
        )

        for query in ["alpha", "FINANCE", "review", "cafe", "", "missing"] {
            let legacy = ProfileQuickCommandProjection.matching(
                profiles,
                search: query,
                organization: organization
            )
            let indexed = ProfileQuickCommandProjection.matching(
                index,
                search: query
            )
            #expect(indexed.map(\.id) == legacy.map(\.id))
        }
        #expect(ProfileQuickCommandProjection.matching(index, search: "alpha").map(\.id) == [byName.id, archived.id])
    }

    @Test func indexedPalettePreservesProfileOrderAndOneHundredResultCap() {
        let profiles = (0..<125).map { index in
            BrowserProfile(
                name: "Synthetic \(index)",
                note: "shared needle"
            )
        }
        let index = ProfileListIndex(profiles: profiles, organization: .empty)
        let legacy = ProfileQuickCommandProjection.matching(
            profiles,
            search: "needle"
        )
        let indexed = ProfileQuickCommandProjection.matching(
            index,
            search: "needle"
        )

        #expect(indexed.count == 100)
        #expect(indexed.map(\.id) == legacy.map(\.id))
        #expect(indexed.map(\.id) == profiles.prefix(100).map(\.id))
    }

    @Test func rebuiltIndexInvalidatesCachedNoteAndFolderDocuments() {
        let folderID = UUID()
        let profile = BrowserProfile(name: "Stable", note: "old marker")
        let oldOrganization = ProfileOrganizationState(
            folders: [ProfileFolder(id: folderID, name: "Old folder")],
            assignmentsByProfileID: [profile.id: folderID]
        )
        let oldIndex = ProfileListIndex(
            profiles: [profile],
            organization: oldOrganization
        )
        var updatedProfile = profile
        updatedProfile.note = "new marker"
        let newOrganization = ProfileOrganizationState(
            folders: [ProfileFolder(id: folderID, name: "New folder")],
            assignmentsByProfileID: [profile.id: folderID]
        )
        let rebuiltIndex = ProfileListIndex(
            profiles: [updatedProfile],
            organization: newOrganization
        )

        #expect(ProfileQuickCommandProjection.matching(oldIndex, search: "old marker").map(\.id) == [profile.id])
        #expect(ProfileQuickCommandProjection.matching(oldIndex, search: "old folder").map(\.id) == [profile.id])
        #expect(ProfileQuickCommandProjection.matching(rebuiltIndex, search: "old marker").isEmpty)
        #expect(ProfileQuickCommandProjection.matching(rebuiltIndex, search: "new marker").map(\.id) == [profile.id])
        #expect(ProfileQuickCommandProjection.matching(rebuiltIndex, search: "old folder").isEmpty)
        #expect(ProfileQuickCommandProjection.matching(rebuiltIndex, search: "new folder").map(\.id) == [profile.id])
    }
}
