import SwiftUI
import SwiftData

struct ImportSettingsView: View {
    @Binding var settings: ImportSettings
    /// Whether the encryption key is unlocked, as the sheet last read it (nil
    /// until read: the hints wait rather than flash "locked"). The sheet owns it
    /// so its Start Import button and these hints agree.
    let keyUnlocked: Bool?
    /// Whether the existing album this import adds to holds encrypted photos (nil
    /// for a new or empty album, and for a multi-album import): if it does and
    /// this import isn't encrypted, the sheet asks first.
    var albumEncryption: Bool? = nil
    var showAlbumDetails: Bool = true
    @Query private var volumes: [VolumeRecord]
    @AppStorage("b2Enabled") private var b2Enabled = false
    @AppStorage("encryptionEnabled") private var encryptionEnabled = false

    @AppStorage("importFormat") private var defaultFormat = ImageFormat.original.rawValue
    @AppStorage("importJpegQuality") private var defaultJpegQuality = 0.85
    @AppStorage("importMaxDimension") private var defaultMaxDimension = 0
    @AppStorage("importGeneratePAR2") private var defaultGeneratePAR2 = true
    @AppStorage(ImportSettings.includeVideosDefaultsKey) private var defaultIncludeVideos = true
    @AppStorage("importDetectNearDuplicates") private var defaultDetectNearDuplicates = true
    @AppStorage("importNearDuplicateThreshold") private var defaultNearDuplicateThreshold = Constants.Dedup.nearDuplicateThreshold

    /// Encryption on by default (Settings > Encryption).
    private var encryptionConfigured: Bool {
        encryptionEnabled && EncryptionService.storedKeyId() != nil
    }

    /// The switch can be changed only while a key is unlocked: on by default, it
    /// then turns encryption off for this one import; off, it turns it on.
    private var encryptionKeyAvailable: Bool {
        EncryptionService.storedKeyId() != nil && keyUnlocked == true
    }

    var body: some View {
        Form {
            if showAlbumDetails {
                Section("Album Details") {
                    TextField("Album Name", text: $settings.albumName)
                        .font(Constants.Design.monoBody)
                        .accessibilityIdentifier("importSettings.albumName")

                    HStack(spacing: 12) {
                        TextField("Year", text: $settings.year)
                            .frame(minWidth: 70)
                            .accessibilityIdentifier("importSettings.year")
                        TextField("Month", text: $settings.month)
                            .frame(minWidth: 55)
                            .accessibilityIdentifier("importSettings.month")
                        TextField("Day", text: $settings.day)
                            .frame(minWidth: 55)
                            .accessibilityIdentifier("importSettings.day")
                    }
                    .font(Constants.Design.monoBody)
                }
            }

            Section("Image Format") {
                Picker("Format", selection: $settings.imageFormat) {
                    ForEach(ImageFormat.allCases, id: \.self) { format in
                        Text(format.rawValue).tag(format)
                    }
                }
                .pickerStyle(.segmented)
                .font(Constants.Design.monoBody)

                if settings.imageFormat == .jpeg || settings.imageFormat == .heic {
                    HStack {
                        Text("Quality")
                            .font(Constants.Design.monoBody)
                        Slider(value: $settings.jpegQuality, in: 0.1...1.0, step: 0.05)
                        Text("\(Int(settings.jpegQuality * 100))%")
                            .font(Constants.Design.monoCaption)
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }

                Picker("Max dimension", selection: $settings.maxDimension) {
                    ForEach(MaxDimension.presets, id: \.self) { dim in
                        Text(dim.label).tag(dim)
                    }
                }
                .font(Constants.Design.monoBody)

                if settings.imageFormat != .original || settings.maxDimension != .original {
                    Text("Images will be converted during import. Originals in Photos are not modified.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                }
            }

            Section("Videos") {
                Toggle("Include videos", isOn: $settings.includeVideos)
                    .accessibilityIdentifier("importSettings.includeVideos")
                if settings.includeVideos {
                    Text("Videos are archived as exported from Photos — format and dimension settings above apply to images only.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                }
            }

            Section("Recovery") {
                Toggle("Generate PAR2 error correction", isOn: $settings.generatePAR2)
                    .accessibilityIdentifier("importSettings.par2")
            }

            Section("Duplicates") {
                Toggle("Detect near-duplicate images", isOn: $settings.detectNearDuplicates)
                    .accessibilityIdentifier("importSettings.nearDupe")
                Text("Uses perceptual hashing to flag visually similar images during import.")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.tertiary)
            }

            Section("Encryption") {
                Toggle("Encrypt files at rest", isOn: $settings.encryptFiles)
                    .disabled(!encryptionKeyAvailable)
                    .accessibilityIdentifier("importSettings.encrypt")
                if settings.encryptFiles {
                    Text("Files will be encrypted with AES-256-GCM before storage. PAR2 recovery data protects the encrypted payload.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                }
                if !encryptionKeyAvailable, keyUnlocked != nil {
                    Text(EncryptionService.storedKeyId() == nil
                         ? "Set up an encryption passphrase in Settings > Encryption to encrypt imports."
                         : encryptionConfigured || settings.encryptFiles
                            ? "Encryption is on, but the key is locked: unlock it in Settings > Encryption to import."
                            : "The encryption key is locked, so this import is stored unencrypted.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                }
                if !settings.encryptFiles, albumEncryption == true || !showAlbumDetails {
                    Text(showAlbumDetails
                         ? "This album's photos are encrypted: you'll be asked how to store the new ones."
                         : "If an album already in your archive holds encrypted photos, you'll be asked how to store its new ones.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.tertiary)
                }
            }

            Section("Local Library") {
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                    Text("~/Pictures/LumiVault")
                        .font(Constants.Design.monoBody)
                }
                Text("Holds your catalog and its recovery files. Images are archived to the volumes and cloud storage selected below — they're kept in the library only if no destination is available.")
                    .font(Constants.Design.monoCaption)
                    .foregroundStyle(.tertiary)
            }

            Section("External Volumes") {
                if volumes.isEmpty {
                    Text("No volumes configured. Add volumes in Settings.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(volumes, id: \.persistentModelID) { volume in
                        Toggle(isOn: volumeBinding(for: volume.volumeID)) {
                            HStack {
                                Image(systemName: "externaldrive")
                                Text(volume.label)
                                    .font(Constants.Design.monoBody)
                            }
                        }
                    }
                }
            }

            Section("Cloud Storage") {
                Toggle("Upload to Backblaze B2", isOn: $settings.uploadToB2)
                    .disabled(!b2Enabled)
                    .accessibilityIdentifier("importSettings.b2Upload")
                    .onChange(of: settings.uploadToB2) { _, enabled in
                        if enabled {
                            if let creds = B2Credentials.load() {
                                settings.b2Credentials = creds
                            }
                        } else {
                            settings.b2Credentials = nil
                        }
                    }

                if !b2Enabled {
                    Text("Configure B2 credentials in Settings first.")
                        .font(Constants.Design.monoCaption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { applyDefaults() }
        .task(id: keyUnlocked) {
            // With encryption on by default, the switch turns it off for one import
            // only while the key is unlocked; locked, it's back on and the sheet
            // holds Start Import until the key is unlocked.
            guard keyUnlocked != nil, encryptionConfigured else { return }
            settings.encryptFiles = true
        }
    }

    private func applyDefaults() {
        // Apply saved import defaults
        settings.imageFormat = ImageFormat(rawValue: defaultFormat) ?? .original
        settings.jpegQuality = defaultJpegQuality
        settings.maxDimension = defaultMaxDimension == 0 ? .original : .capped(defaultMaxDimension)
        settings.generatePAR2 = defaultGeneratePAR2
        settings.includeVideos = defaultIncludeVideos
        settings.detectNearDuplicates = defaultDetectNearDuplicates
        settings.nearDuplicateThreshold = defaultNearDuplicateThreshold

        // Pre-select all configured volumes
        if settings.targetVolumeIDs.isEmpty && !volumes.isEmpty {
            settings.targetVolumeIDs = volumes.map(\.volumeID)
        }

        // The encryption default (Settings > Encryption)
        settings.encryptFiles = encryptionConfigured

        // Enable B2 upload if credentials are configured
        if !settings.uploadToB2 && b2Enabled {
            if let creds = B2Credentials.load() {
                settings.uploadToB2 = true
                settings.b2Credentials = creds
            }
        }
    }

    private func volumeBinding(for volumeID: String) -> Binding<Bool> {
        Binding(
            get: { settings.targetVolumeIDs.contains(volumeID) },
            set: { isSelected in
                if isSelected {
                    settings.targetVolumeIDs.append(volumeID)
                } else {
                    settings.targetVolumeIDs.removeAll { $0 == volumeID }
                }
            }
        )
    }
}
