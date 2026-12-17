# TODO — Consolidated Action Items

Open work only; finished items are removed (git history keeps them). Collected from ARCHITECTURE-macOS.md, TEST-PLAN.md, and the limitations recorded in PRs.

---

## Future Development

### Priority

- [ ] **Encrypt files over 2 GB.** CryptoKit's AES-GCM is one-shot in memory, so files over `Constants.Media.encryptionSizeLimit` (2 GB, in practice large videos) are archived unencrypted, with a warning. PRIVACY.md and the 1.2.1 release notes both say so. Streaming encryption (sealing the file in chunks) would lift the cap. It needs a new on-disk format that older catalogs and copies must still read, so treat it as a catalog-format change.

### Deferred from v1

Source: ARCHITECTURE-macOS.md Section 11

- [ ] iOS / iPadOS companion app (catalog viewable via iCloud, no native app yet)
- [ ] Video: transcoding
- [ ] Video: near-duplicate detection
- [ ] Video: Live Photo paired video (Live Photos import as their still today)

### Ideas (offered, not yet requested)

- [ ] Default an import's album date from a date in the album's name.
- [ ] Say "already in B2" in the import summary for photos adopted rather than uploaded.
- [ ] Show a photos · videos count in the sidebar.

---

## Known Limitations

Documented in PRs, not yet scheduled.

- [ ] **Deletion records last one session.** After a relaunch the loaded catalog has no deletion markers, so a merge with an older iCloud copy can bring back photos this Mac deleted while iCloud was unreachable. (#65)
- [ ] **A partly re-imported deleted album.** Re-importing clears the album's deletion record, so a Mac that never saw the delete keeps the photos that weren't re-imported. (#66)
- [ ] **A same-name duplicate left out of an album keeps showing as new in Photos**, since that asset never joins the album. Making the library monitor remember the exclusion needs a SwiftData schema change. (#67)
- [ ] **A re-sync with no connected volume and B2 off saves to `~/Pictures/LumiVault` without warning.** The drag-in and Photos import sheets ask first; the re-sync sheet doesn't.
- [ ] **The help search index is stale.** `LumiVault.helpindex` wasn't rebuilt after the drag-and-drop and encryption help pages changed, because today's `hiutil` writes a newer format than the committed index. Rebuild it and check search in Help Viewer before committing.
- [ ] **Smaller:**
  - The album picker's indicators can be stale for a few seconds after toggling Include videos. (#73)
  - B2 relinking matches files by name and size, not content. (#66)
  - A re-sync that removes all of an encrypted album's own photos decides the additions' encryption from the shared photos left behind (the trade-off kept in #79).

---

## Automated Test Coverage Gaps

Source: TEST-PLAN.md "Remaining Automated Test TODOs"

- [ ] **SyncCoordinator: iCloud monitoring, the settings-push delay, `pushAfterLocalChange`.** Hydration, migration, catalog sessions, pause and recovery are covered (`SyncCoordinatorTests`, 95 tests). These three still orchestrate several services, UserDefaults and SwiftData, and need injection points.
- [ ] **PipelinedImportCoordinator: per-stage cancellation and finishing on an unexpected exit.** End-to-end imports, re-syncs, cancellation that keeps what was archived, copy-error isolation and duplicates are covered (`PipelineOrchestrationTests`). Only these two edges remain.
- [ ] **ThumbnailService: regeneration from a mounted volume.** The on-disk layout, the decode and the in-memory cache are covered (`ThumbnailCacheTests`). Regeneration still needs a volume with real images.
- [ ] **PerceptualHash: visually different images give different hashes.** Blocked when CI ran headless (CIContext rendered all-white at 9x8). CI now runs on the self-hosted Mac mini with a logged-in desktop session, so retry there. Write the test if it renders; drop the item if not.
- [ ] **Hydration complexity guard (O(N) vs O(N²))** — blocked, not merely unwritten. A ratio assertion was implemented and removed after CI measured 4x the catalog costing 8.5x the time *with* the batch-load fix in place; SwiftData's per-insert cost grows with store size, so no threshold separates the fixed shape from the quadratic one. Counting `FetchDescriptor` executions would be the right guard, but `ModelContext` offers no way to intercept them.

---

## Manual Test Cases Not Automatable

Require physical hardware, external services, or inter-process interaction.

Source: TEST-PLAN.md "Manual Test Cases NOT Automated"

- TC-5 (Drag & Drop) — XCUIAutomation cannot simulate inter-process drag from Finder
- TC-8, TC-9, TC-25 (Volumes) — require physical external drive + NSOpenPanel
- TC-10, TC-19 (PAR2/Integrity) — require file corruption between UI steps
- TC-12, TC-13 (B2 Upload) — upload verification requires external B2 API checks
- TC-14 (iCloud Sync) — requires two physical devices with same iCloud account
- TC-18 (Reconciliation) — requires pre-staged volume discrepancies
- TC-23 (Edge Cases) — require external failure conditions (full disk, network drop)
- TC-24 (Tip Jar) — StoreKit sandbox interaction unreliable in UI tests
