import SwiftUI
import SwiftData

struct IntegritySheet: View {
    let title: String
    let images: [ImageRecord]
    @Query private var volumes: [VolumeRecord]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(SyncCoordinator.self) private var syncCoordinator
    @Environment(\.encryptionService) private var encryptionService
    @AppStorage("b2Enabled") private var b2Enabled = false

    @State private var phase: IntegrityPhase = .scanning
    @State private var progress = ReconciliationProgress()
    @State private var repairResults: [RepairResult] = []
    @State private var healResults: [HealResult] = []
    @State private var report: ReconciliationReport?
    @State private var showingDetails = false
    @State private var isHealing = false
    /// The running heal. Cancelled if the sheet closes while it still waits for the
    /// catalog session — otherwise it would start, hours later, from a sheet the
    /// user had dismissed. Once healing starts it runs to the end.
    @State private var healTask: Task<Void, Never>?
    /// Set when a heal is refused because catalog changes are paused.
    @State private var healErrorMessage: String?

    private let reconciliationService = ReconciliationService()

    private var volumeLabelMap: [String: String] {
        Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, $0.label) })
    }

    /// Discrepancies the heal pass can act on: a file missing from a volume that
    /// may still exist on a sibling volume or in B2.
    private var healableCount: Int {
        report?.discrepancies.filter {
            if case .danglingLocation = $0.kind { return true }
            return false
        }.count ?? 0
    }

    var body: some View {
        VStack(spacing: 16) {
            // Header
            HStack {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(Constants.Design.accentColor)
                Text("Verifying \(title)")
                    .font(Constants.Design.monoHeadline)
                    .lineLimit(1)
            }
            .padding(.top)

            Divider()

            // Content
            switch phase {
            case .scanning:
                scanningView
            case .complete:
                completeView
            }

            Divider()

            // Actions
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(phase == .scanning || isHealing)
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .frame(width: 400, height: 340)
        .sheet(isPresented: $showingDetails) {
            if let report {
                IntegrityDetailsSheet(
                    discrepancies: report.discrepancies,
                    repairResults: repairResults,
                    volumeLabels: volumeLabelMap
                )
            }
        }
        .task { await runVerification() }
        .onDisappear { healTask?.cancel() }
        .alert("Catalog Not Updated", isPresented: Binding(
            get: { healErrorMessage != nil },
            set: { if !$0 { healErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(healErrorMessage ?? "")
        }
    }

    // MARK: - Views

    private var scanningView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView(value: progress.fraction)
                .padding(.horizontal, 32)
            Text(progress.phase.rawValue)
                .font(Constants.Design.monoBody)
                .foregroundStyle(.secondary)
            HStack(spacing: 24) {
                IntegrityStat(label: "Checked", value: progress.processedItems)
                IntegrityStat(label: "Issues", value: progress.discrepanciesFound)
            }
            Spacer()
        }
    }

    private var completeView: some View {
        Group {
            if let report, report.discrepancies.isEmpty && repairResults.isEmpty && healResults.isEmpty {
                // Encrypted photos it couldn't check (key locked, copy unreadable) aren't "all clear".
                let unverified = report.unverifiedEncrypted
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: unverified > 0 ? "lock.circle" : "checkmark.circle")
                        .font(.system(size: 32))
                        .foregroundStyle(unverified > 0 ? .orange : .green)
                    Text(unverified > 0 ? "No corruption found" : "All clear")
                        .font(Constants.Design.monoHeadline)
                        .foregroundStyle(.secondary)
                    Text(unverified > 0
                         ? "\(unverified) encrypted photo(s) couldn't be verified (key locked, or a copy unreadable). If the key is locked, unlock it in Settings > Encryption and verify again."
                         : "No corruption detected across\n\(report.scannedImages) images, \(report.scannedVolumes) volumes.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if !repairResults.isEmpty || !healResults.isEmpty {
                VStack(spacing: 0) {
                    List {
                        if !repairResults.isEmpty {
                            Section("Repairs") {
                                ForEach(repairResults, id: \.sha256) { result in
                                    RepairResultRow(result: result)
                                }
                            }
                        }
                        if !healResults.isEmpty {
                            Section("Restored Replicas") {
                                ForEach(Array(healResults.enumerated()), id: \.offset) { _, result in
                                    HealResultRow(result: result, volumeLabels: volumeLabelMap)
                                }
                            }
                        }
                    }
                    completeFooter
                }
            } else if report != nil {
                // Discrepancies found but no repair/heal results yet (non-hash issues)
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32))
                        .foregroundStyle(.orange)
                    Text("\(report?.discrepancies.count ?? 0) issues found")
                        .font(Constants.Design.monoHeadline)
                        .foregroundStyle(.secondary)
                    completeFooter
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .safeAreaInset(edge: .bottom) {
            // With other results shown, the unverified count still has to be said.
            if let report, report.unverifiedEncrypted > 0,
               !(report.discrepancies.isEmpty && repairResults.isEmpty && healResults.isEmpty) {
                Text("\(report.unverifiedEncrypted) encrypted photo(s) couldn't be verified (key locked, or a copy unreadable).")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            }
        }
    }

    /// Footer shown after a scan: optional "restore missing replicas" action plus
    /// a details link. The restore button is opt-in — it only acts when tapped.
    @ViewBuilder
    private var completeFooter: some View {
        HStack(spacing: 12) {
            if healableCount > 0 {
                Button(isHealing
                       ? (progress.phase == .waitingForCatalog ? "Waiting for other catalog work..." : "Restoring...")
                       : "Restore Missing Replicas") {
                    healTask = Task { await runHeal() }
                }
                .font(Constants.Design.monoCaption)
                .disabled(isHealing)
                .accessibilityIdentifier("integrity.healMissing")
            }
            if let report, !report.discrepancies.isEmpty {
                Button("Show Details") { showingDetails = true }
                    .font(Constants.Design.monoCaption)
                    .disabled(isHealing)
            }
        }
        .padding(.top, 8)
    }

    // MARK: - Verification

    /// Snapshots of the images still in the store. A record deleted since the sheet
    /// opened (e.g. a peer's deletion applied by a sync) is skipped: it must not be
    /// healed back, and reading a deleted model traps.
    private func makeSnapshots() -> [ImageSnapshot] {
        images.filter(\.isLive).map { image in
            ImageSnapshot(
                sha256: image.sha256,
                filename: image.filename,
                par2Filename: image.par2Filename,
                b2FileId: image.b2FileId,
                storageLocations: image.storageLocations,
                albumPath: image.primaryAlbum.map { "\($0.year)/\($0.month)/\($0.day)/\($0.name)" } ?? "",
                isEncrypted: image.isEncrypted,
                sizeBytes: image.sizeBytes,
                encryptionNonce: image.encryptionNonce,
                encryptionKeyId: image.encryptionKeyId
            )
        }
    }

    private func resolveVolumeSnapshots() -> [VolumeSnapshot] {
        volumes.compactMap { volume in
            guard let url = try? BookmarkResolver.resolveAndAccess(volume.bookmarkData) else { return nil }
            return VolumeSnapshot(volumeID: volume.volumeID, label: volume.label, mountURL: url)
        }
    }

    private func runVerification() async {
        let snapshots = makeSnapshots()
        let volumeSnapshots = resolveVolumeSnapshots()
        // Include the local library as a first-class verify/repair target.
        let allTargets = [StorageResolver.librarySnapshot()] + volumeSnapshots

        // Per-album/-image verify stays scoped to volumes: passing B2 credentials
        // here would make `diffB2` treat every B2 object outside this subset as an
        // orphan. B2 is still usable as a heal *source* via `runHeal()`.
        let result = await reconciliationService.reconcile(
            snapshots: snapshots,
            volumes: allTargets,
            b2Credentials: nil,
            verifyHashes: true,
            scanOrphans: false,
            keyring: await encryptionService.keyring(),
            progress: progress
        )

        // Auto-repair any hash mismatches
        let repairs = await reconciliationService.repairCorruptedFiles(
            discrepancies: result.discrepancies,
            snapshots: snapshots,
            volumes: allTargets,
            keyring: await encryptionService.keyring(),
            progress: progress
        )

        for vs in volumeSnapshots {
            vs.mountURL.stopAccessingSecurityScopedResource()
        }

        self.repairResults = repairs
        self.report = result
        self.phase = .complete
    }

    /// Opt-in: restore files flagged missing from a volume by copying them back
    /// from a healthy sibling volume or from B2, then re-verify.
    private func runHeal() async {
        guard let report, report.discrepancies.contains(where: ReconciliationService.isHealable) else { return }
        isHealing = true
        defer { isHealing = false }

        let volumeSnapshots = resolveVolumeSnapshots()
        // Include the local library as a first-class heal target/source.
        let allTargets = [StorageResolver.librarySnapshot()] + volumeSnapshots
        let b2Creds = b2Enabled ? B2Credentials.load() : nil

        // One catalog session from the first re-upload to the catalog recording its
        // new fileId: waits for any import, sync or restore, and refuses — before
        // anything is uploaded — while catalog changes are paused.
        let heals: [HealResult]
        let catalogError: String?
        do {
            (heals, catalogError) = try await syncCoordinator.performCatalogEdit(onWait: {
                progress.phase = .waitingForCatalog
            }) { editor in
                // Cancelled while waiting (the sheet closed): nothing touched yet.
                try Task.checkCancellation()
                progress.phase = .healing
                // Re-read inside the session: the report dates from before the wait,
                // and a sync that ran first may have deleted photos it lists —
                // healing those would re-upload deleted files as orphans.
                let snapshots = makeSnapshots()
                let keyring = await encryptionService.keyring()
                let liveSHAs = Set(snapshots.map(\.sha256))
                let discrepancies = report.discrepancies.filter { liveSHAs.contains($0.sha256) }
                // Its own task: once started, the heal is not cut off half-way.
                let heals = await Task {
                    await reconciliationService.healReplicas(
                        discrepancies: discrepancies,
                        snapshots: snapshots,
                        volumes: allTargets,
                        b2Credentials: b2Creds,
                        keyring: keyring,
                        progress: progress
                    )
                }.value

                // Persist any new B2 fileIds (re-uploads) to catalog.json, then — once
                // it has them — to SwiftData, so the two never disagree.
                let updates = ReconciliationService.b2FileIdUpdates(for: heals, snapshots: snapshots)
                let catalogError = await SyncCoordinator.catalogNotUpdated(after: "B2 files were re-uploaded or relinked") {
                    try await editor.recordB2FileIds(updates)
                }
                if catalogError == nil {
                    // Looked up once, not per heal: a relink pass can be thousands.
                    let recordsBySHA = Dictionary(images.filter(\.isLive).map { ($0.sha256, $0) },
                                                  uniquingKeysWith: { first, _ in first })
                    for update in updates { recordsBySHA[update.sha256]?.b2FileId = update.fileId }
                    try? modelContext.save()
                }
                return (heals, catalogError)
            }
        } catch {
            for vs in volumeSnapshots {
                vs.mountURL.stopAccessingSecurityScopedResource()
            }
            progress.phase = .complete
            if !(error is CancellationError) {
                healErrorMessage = "Missing replicas were not healed. " + error.localizedDescription
            }
            return
        }

        // New B2 fileIds are in the local catalog now; send it on (iCloud, volumes,
        // B2), outside the session the heal held — unless the catalog save failed,
        // when the copies sent would disagree with the one on disk.
        if let catalogError {
            healErrorMessage = catalogError
        } else if heals.contains(where: { $0.outcome.b2FileIdToRecord != nil }) {
            await Task { await syncCoordinator.pushAfterLocalChange(reloadFromDisk: false) }.value
        }

        // Re-verify so the report reflects the restored state.
        let result = await reconciliationService.reconcile(
            snapshots: makeSnapshots(),
            volumes: allTargets,
            b2Credentials: nil,
            verifyHashes: true,
            scanOrphans: false,
            keyring: await encryptionService.keyring(),
            progress: progress
        )

        for vs in volumeSnapshots {
            vs.mountURL.stopAccessingSecurityScopedResource()
        }

        self.healResults = heals
        self.report = result
    }

    // MARK: - Types

    private enum IntegrityPhase {
        case scanning, complete
    }
}

// MARK: - Details Sheet

private struct IntegrityDetailsSheet: View {
    let discrepancies: [Discrepancy]
    let repairResults: [RepairResult]
    let volumeLabels: [String: String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "list.bullet.rectangle")
                    .foregroundStyle(Constants.Design.accentColor)
                Text("\(discrepancies.count) Issues")
                    .font(Constants.Design.monoHeadline)
            }
            .padding(.top)

            Divider()

            List {
                ForEach(discrepancies) { discrepancy in
                    DiscrepancyRow(
                        discrepancy: discrepancy,
                        repairResult: repairResults.first { $0.sha256 == discrepancy.sha256 },
                        volumeLabels: volumeLabels
                    )
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .frame(width: 500, height: 400)
    }
}

private struct IntegrityStat: View {
    let label: String
    let value: Int

    var body: some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(Constants.Design.monoTitle3)
            Text(label)
                .font(Constants.Design.monoCaption)
                .foregroundStyle(.secondary)
        }
    }
}
