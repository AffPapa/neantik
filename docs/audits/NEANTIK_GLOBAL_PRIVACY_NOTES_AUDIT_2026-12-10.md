# NeAntik Mac Lite: privacy, notes, profile switching and performance audit

Date: 2026-12-10

## Scope and evidence boundary

- Checkout: `.work-neantik-mac-lite`, branch `codex/neantik-mac-lite`, base `b53255010956c53e8c8a52dafbf6872a11b201ff` (same as `origin/codex/neantik-mac-lite` before edits).
- Product surface: NeAntik Mac Lite manager, profile metadata and restore flows.
- No user profile store, BrowserData, Keychain, real cookies, proxy credentials, or personal notes were accessed.
- This report covers source inspection, synthetic unit tests, and mock data benchmarks. It does not qualify a signed release, live profile A→B→A run, network route, DNS/WebRTC behavior, or rendered GUI on a device.

## Changes made

1. **Notes in profile details and palette:** the detail screen always shows a “Заметка профиля” card. Empty notes have a clear empty state and “Добавить заметку…” action. The quick-command palette now also has an “Добавить заметку” / “Изменить заметку” action for the selected stopped profile, opening the existing editor directly on the note field. It is disabled while that profile runs, does not reveal note text in command results, and preserves the existing navigation flow.
2. **Faster quick profile search:** the profile command palette now uses the profile-list index's cached normalized search documents for profile and folder matching. Results preserve prior ordering, archived-profile scope, and the 100-result cap. Search semantics are compared with the previous path in tests.
3. **Recovery metadata redaction:** active `profiles.json` still stores notes in plaintext. Newly written `profiles.previous.json` snapshots omit note text; corrupt metadata now gets a small diagnostic receipt with event kind and byte count instead of a raw rejected copy. Recovery from the previous snapshot may therefore restore a profile without its old note.
4. **Restore receipt cleanup:** new versioned finalized restore receipts remove verified note-bearing metadata images idempotently after finalization while retaining the old BrowserData tree. The privacy state binds the cleaned recovery snapshot and active profile file by hash. A pending transaction still retains exact metadata needed to complete or roll back. New versioned pre-activation transaction directories are swept on the next metadata read without deleting the staged BrowserData tree.
5. **macOS temp-root compatibility:** the new cleanup opens the final owned root with `O_NOFOLLOW` and performs operations relative to its descriptor. This supports macOS `/var` and `/tmp` ancestor aliases while retaining final-root ownership checks.
6. **Localization and policy:** English strings were added for the new note empty state. Russian and English privacy/recovery documentation now explains plaintext active notes, note-free new snapshots, active journal behavior, old artifact limitations, permissions, and no secure-erasure promise.

## Privacy and isolation findings

- Source inspection confirms Chromium profile data roots and WebKit persistent stores are keyed by profile identity; existing source tests cover portions of storage separation and restart behavior. This is not a fresh runtime isolation proof for this candidate.
- Profile metadata remains local and includes note text in the active file. Permission modes `0700` for directories and `0600` for files restrict other local users; they are not encryption.
- New recovery behavior reduces additional note-bearing copies. Historical unversioned receipts/preparing directories and previously created raw `Recovery/profiles-rejected-*.json` may still contain notes and are intentionally not auto-deleted because they may be recovery material.
- Do not describe NeAntik as anonymous or as bypassing anti-fraud checks. The product claim supported here is separate, repeatable profile environments with reduced cross-profile leakage.

## UX and competitor review

Primary product documentation reviewed:

- [Mozilla Firefox Containers](https://support.mozilla.org/en-US/kb/how-use-firefox-containers): visible, selectable contexts from the main browser interface; useful model for keeping switching close to the current workflow.
- [Vivaldi Notes Panel](https://help.vivaldi.com/desktop/panels/notes/): a persistent side panel and searchable notes; useful model for fast note access and capture.
- [Google Chrome profiles](https://support.google.com/chrome/answer/2364824): profile separation is a browser-state boundary, but people with access to the device can switch profiles; make local access expectations clear.
- [Dolphin Anty application interface](https://docs.dolphin-anty.com/en/interface-dolphin-anty/application-interface-dolphin-anty): search, filters, custom list columns, and archive/trash states; adopt list discoverability only, not anti-fraud automation features.
- [Multilogin profile and folder notes](https://multilogin.com/help/how-to-use-profile-and-folder-notes/): notes are visible in profile/folder management, but the documented notes are not searchable; NeAntik should keep note text private in rows while making the detail empty state obvious.

Current NeAntik manager already offers direct profile search and a quick-command palette; this audit reused those paths and removed repeated palette search-document construction. A separate dashboard would add another navigation step, so the useful follow-up is to keep profile actions reachable from both the list and detail screen and retain shortcut discoverability. The note action is implemented; narrow-window layout and keyboard-only use still need a rendered UI check.

## Performance measurement

Synthetic XCTest benchmark: 100, 1,000 and 5,000 profiles, each with long Unicode notes; 50 measured samples after warm-up. This is a local host microbenchmark, not a device latency promise.

At 5,000 profiles:

- Palette note search with recomputed search documents: p50 90.1 ms, p95 97.3 ms.
- Palette note search with the cached profile index: p50 26.0 ms, p95 28.9 ms.
- Main profile note search: p50 131.2 ms, p95 139.4 ms.
- Building the 5,000-profile index: p50 113.4 ms, p95 122.2 ms.

At 1,000 profiles, recomputed palette search was p50 90.0 ms versus 25.9 ms indexed. The optimization pays when the index already exists; rebuilding that index remains a measurable cost, so continue to tie cache invalidation to profile-list revisions and benchmark on target hardware before claiming user-visible latency.

## Verification

- `python3 -B scripts/test-manager-fast.py --all`: PASS, 2,021 tests in 234 suites; exact receipt `.build/neantik-local/test-receipts/20261210T143938Z-37349.json`; `sourceUnchangedDuringRun: true`; no release gate.
- `PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/tests -p 'test_*.py'`: PASS, 2,378 tests, 135 skipped.
- Focused affected Swift suites: PASS, 85 tests across BrowserDataRestoreTransactionTests, ProfileStoreTests, ProfileQuickCommandProjectionTests, and ManagerSearchBenchmarkTests.
- `test_english_localization_coverage`: PASS, 3 tests.
- `git diff --check`: PASS.
- `scripts/native-qa-readiness.py --check`: resources eligible (`eligibleForAttempt: true`), but reports `status: not-run` and explicitly says resource observation only. No app/browser was launched; runtime A→B→A, rendered UI, route/DNS/WebRTC, crash recovery on a running app, and VoiceOver remain unverified.
- After adding the palette note action and its EN/RU strings, `python3 -B scripts/test-manager-fast.py --suite ProfileQuickCommandProjectionTests`: PASS, 4 tests, receipt `.build/neantik-local/test-receipts/20261210T163520Z-95120.json`; the first run was blocked by cache write access and was not counted as a product failure.

## Next verification priorities

1. Prepare an exact private QA bundle bound to the current source and run only the documented synthetic-data protocol with mock Keychain and a private root; capture Chromium and WebKit A→B→A independently.
2. Exercise the notes empty/editor flow at narrow window sizes and keyboard-only navigation on the exact bundle.
3. Run manager startup/search latency and memory checks on target hardware; the benchmark here isolates search code only.
4. Reconcile or manually remove legacy note-bearing recovery artifacts only after confirming they are not needed; preserve the old BrowserData tree and do not claim secure erasure.
