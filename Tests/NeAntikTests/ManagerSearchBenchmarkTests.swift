import Foundation
import Testing
@testable import NeAntik

struct ManagerSearchBenchmarkTests {
    @Test func metadataSearchPercentiles() {
        for count in [100, 1_000, 5_000] {
            let profiles = (0..<count).map { index in
                let baseNote = String(
                    repeating: "Заметка café — рабочий контекст профиля, детали и follow-up. ",
                    count: 12
                )
                let note = index.isMultiple(of: 10)
                    ? baseNote + "конфиденциальный"
                    : baseNote + "планирование"
                return BrowserProfile(
                    name: "Synthetic \(index)",
                    tags: ["group-\(index % 10)"],
                    note: note
                )
            }
            let expectedNoteMatches = (count + 9) / 10
            var indexBuildSamples: [Double] = []
            var samples: [Double] = []
            var paletteSamples: [Double] = []
            var noteSearchSamples: [Double] = []
            var notePaletteRecomputedSamples: [Double] = []
            var notePaletteIndexedSamples: [Double] = []
            for iteration in 0..<55 {
                let indexStart = ContinuousClock.now
                let index = ProfileListIndex(
                    profiles: profiles,
                    organization: .empty
                )
                let indexElapsed = indexStart.duration(to: .now)

                let start = ContinuousClock.now
                let state = ProfileListViewState(index: index, query: .default,
                    searchText: "Synthetic \(iteration % 10)")
                #expect(!state.visibleProfiles.isEmpty)
                let elapsed = start.duration(to: .now)

                let noteSearchStart = ContinuousClock.now
                let noteState = ProfileListViewState(
                    index: index,
                    query: .default,
                    searchText: "конфиденциальный"
                )
                let noteSearchElapsed = noteSearchStart.duration(to: .now)
                #expect(noteState.visibleProfiles.count == expectedNoteMatches)
                #expect(ProfileListViewState(
                    index: index,
                    query: .default,
                    searchText: "несуществующий"
                ).visibleProfiles.isEmpty)

                let paletteStart = ContinuousClock.now
                let matches = ProfileQuickCommandProjection.matching(profiles, search: "Synthetic \(iteration % 10)")
                #expect(!matches.isEmpty && matches.count <= 100)
                let paletteElapsed = paletteStart.duration(to: .now)

                let notePaletteRecomputedStart = ContinuousClock.now
                let recomputedNoteMatches = ProfileQuickCommandProjection.matching(
                    profiles,
                    search: "конфиденциальный"
                )
                let notePaletteRecomputedElapsed = notePaletteRecomputedStart.duration(to: .now)
                #expect(recomputedNoteMatches.count == min(expectedNoteMatches, 100))

                let notePaletteIndexedStart = ContinuousClock.now
                let indexedNoteMatches = ProfileQuickCommandProjection.matching(
                    index,
                    search: "конфиденциальный"
                )
                let notePaletteIndexedElapsed = notePaletteIndexedStart.duration(to: .now)
                #expect(indexedNoteMatches.map(\.id) == recomputedNoteMatches.map(\.id))

                if iteration >= 5 {
                    indexBuildSamples.append(milliseconds(indexElapsed))
                    paletteSamples.append(Double(paletteElapsed.components.seconds) * 1000 + Double(paletteElapsed.components.attoseconds) / 1e15)
                    noteSearchSamples.append(milliseconds(noteSearchElapsed))
                    notePaletteRecomputedSamples.append(milliseconds(notePaletteRecomputedElapsed))
                    notePaletteIndexedSamples.append(milliseconds(notePaletteIndexedElapsed))
                    samples.append(milliseconds(elapsed))
                }
            }
            report("MANAGER_INDEX_BUILD", count: count, samples: indexBuildSamples)
            report("MANAGER_PALETTE_FILTER", count: count, samples: paletteSamples)
            report("MANAGER_SEARCH", count: count, samples: samples)
            report("MANAGER_NOTE_SEARCH", count: count, samples: noteSearchSamples)
            report("MANAGER_NOTE_PALETTE_RECOMPUTED", count: count, samples: notePaletteRecomputedSamples)
            report("MANAGER_NOTE_PALETTE_INDEXED", count: count, samples: notePaletteIndexedSamples)
        }
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 +
            Double(duration.components.attoseconds) / 1e15
    }

    private func report(_ label: String, count: Int, samples: [Double]) {
        let sorted = samples.sorted()
        guard sorted.count == 50 else {
            Issue.record("Expected 50 benchmark samples")
            return
        }
        print("\(label) count=\(count) n=\(sorted.count) p50_ms=\(sorted[24]) p95_ms=\(sorted[47])")
    }
}
