import SwiftUI
import SwiftData

struct VolumeListView: View {
    @Query private var volumes: [VolumeRecord]
    @AppStorage("b2Enabled") private var b2Enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Storage")
                .font(Constants.Design.monoHeadline)
                .padding(.horizontal)
                .padding(.top, 12)
                .padding(.bottom, 8)

            if volumes.isEmpty && !b2Enabled {
                ContentUnavailableView {
                    Label("No Storage", systemImage: "externaldrive")
                } description: {
                    Text("Add a volume or configure B2 in Settings.")
                        .font(Constants.Design.monoCaption)
                }
            } else {
                List {
                    if !volumes.isEmpty {
                        Section("Volumes") {
                            ForEach(volumes, id: \.persistentModelID) { volume in
                                VolumeRow(volume: volume)
                            }
                        }
                    }

                    if b2Enabled {
                        Section("Backblaze B2") {
                            B2StatsRow()
                        }
                    }
                }
            }
        }
    }
}

private struct B2StatsRow: View {
    /// Owned here rather than by `VolumeListView`, so the sidebar holds no
    /// all-images query unless B2 is enabled. Fetches only the two fields the row
    /// reads; it stays a live `@Query` so the counts still tick during an import.
    @Query(B2StatsRow.statsDescriptor) private var images: [ImageRecord]

    private static var statsDescriptor: FetchDescriptor<ImageRecord> {
        var descriptor = FetchDescriptor<ImageRecord>()
        descriptor.propertiesToFetch = [\.b2FileId, \.sizeBytes]
        return descriptor
    }

    var body: some View {
        // One pass. This re-runs on every change to any image record — on each
        // import step — and used to filter the whole library twice and reduce it
        // twice per render.
        let stats = B2UploadStats(images)
        let uploadedCount = stats.uploadedCount
        let uploadedBytes = stats.uploadedBytes
        let pendingCount = stats.pendingCount
        let pendingBytes = stats.pendingBytes

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "cloud.fill")
                    .font(.title3)
                    .foregroundStyle(.blue)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(uploadedCount) of \(uploadedCount + pendingCount) photos uploaded")
                        .font(Constants.Design.monoBody)
                    Text(ByteCountFormatter.string(fromByteCount: uploadedBytes, countStyle: .file))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if pendingCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text("\(pendingCount) pending (\(ByteCountFormatter.string(fromByteCount: pendingBytes, countStyle: .file)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.orange)
                }
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct VolumeRow: View {
    let volume: VolumeRecord

    var body: some View {
        let mounted = isMounted

        HStack(spacing: 10) {
            Image(systemName: mounted ? "externaldrive.fill" : "externaldrive")
                .font(.title3)
                .foregroundStyle(mounted ? .green : .secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(volume.label)
                        .font(Constants.Design.monoBody)
                    if !mounted {
                        Text("Disconnected")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.15), in: Capsule())
                    }
                }
                if mounted, let info = diskSpaceInfo {
                    HStack(spacing: 4) {
                        SpaceBar(used: info.used, total: info.total)
                            .frame(width: 60, height: 4)
                        Text("\(formatBytes(info.free)) free of \(formatBytes(info.total))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                if let synced = volume.lastSyncedAt {
                    Text("Synced \(synced, format: .relative(presentation: .named))")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Never synced")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var isMounted: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: volume.mountPoint, isDirectory: &isDir)
    }

    private var diskSpaceInfo: (total: Int64, free: Int64, used: Int64)? {
        let url = URL(fileURLWithPath: volume.mountPoint)
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = values.volumeTotalCapacity,
              let free = values.volumeAvailableCapacity else { return nil }
        return (Int64(total), Int64(free), Int64(total - free))
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct SpaceBar: View {
    let used: Int64
    let total: Int64

    var body: some View {
        GeometryReader { geo in
            let fraction = total > 0 ? CGFloat(used) / CGFloat(total) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.quaternary)
                Capsule()
                    .fill(fraction > 0.9 ? .red : fraction > 0.75 ? .orange : .blue)
                    .frame(width: geo.size.width * fraction)
            }
        }
    }
}

/// Upload totals for the sidebar's B2 row, accumulated in a single pass.
struct B2UploadStats: Equatable {
    private(set) var uploadedCount = 0
    private(set) var uploadedBytes: Int64 = 0
    private(set) var pendingCount = 0
    private(set) var pendingBytes: Int64 = 0

    init(_ images: [ImageRecord]) {
        for image in images {
            if image.b2FileId != nil {
                uploadedCount += 1
                uploadedBytes += image.sizeBytes
            } else {
                pendingCount += 1
                pendingBytes += image.sizeBytes
            }
        }
    }
}
