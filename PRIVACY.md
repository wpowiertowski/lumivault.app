# Privacy Policy

**Effective date:** December 13, 2026
**Applies to:** LumiVault for macOS (bundle identifier `app.lumivault`), including the Mac App Store release

LumiVault is a local-first photo archiving app. Your photos, their metadata and your credentials stay on your own devices and in services you control yourself. This policy describes exactly what the app does and does not do with your data.

## Short version

- LumiVault does not collect, transmit or share any personal information with the developer.
- There is no analytics, telemetry, crash reporting, advertising or third-party SDK of any kind.
- Your photos and catalog stay on your Mac and on external drives you choose. They go to your own iCloud Drive and your own Backblaze B2 bucket only if you turn those on.
- The developer never sees your photos, your catalog, your B2 credentials, your encryption passphrase or your payment information.

## Data the app handles

### Photos and metadata

When you import an album, LumiVault reads photos and videos from your Apple Photos library, or from files you drag in, along with their metadata (EXIF, including location if the photo has it, and file dates). It computes SHA-256 and perceptual hashes and generates PAR2 error-correction data, all on your Mac. LumiVault never modifies or deletes anything in your Apple Photos library.

Imported photos and videos are written to:

- the library folder `~/Pictures/LumiVault` on your Mac;
- the external volumes you add in **Settings → Volumes**;
- your own Backblaze B2 bucket, only if you turn on B2 in **Settings → B2**.

An index of your archive, `catalog.json`, is written to `~/Pictures/LumiVault`. It lists album names, dates, file names, sizes, hashes, B2 file IDs and, for encrypted files, the encryption key ID and nonce. If iCloud sync is on, it is synced through your own iCloud Drive container (`iCloud.app.lumivault`). A backup copy is also written to each of your volumes and, if B2 is on, to your B2 bucket.

### Settings sync (iCloud)

If iCloud sync is on, a `settings.json` document is synced through the same iCloud container so your preferences follow you across your Macs. It contains only configuration:

- import preferences (format, JPEG quality, maximum dimension, near-duplicate detection, PAR2 redundancy);
- whether B2 is on, your bucket name, and whether B2 credentials sync through iCloud Keychain;
- whether encryption is on, and the key identifier and PBKDF2 salt of each encryption key your Macs use;
- the names and identifiers of the volumes registered on each Mac.

It never contains photos, thumbnails, your B2 application key, your encryption passphrase or any encryption key.

### Backblaze B2 credentials

If you turn on B2, your B2 application key ID and key are stored in the macOS Keychain. By default that Keychain item stays on your Mac. You can turn on **Sync credentials via iCloud Keychain** in **Settings → B2** (off by default) so your other Macs can use B2 without entering the key again. That sync is handled entirely by Apple.

The credentials are sent only to Backblaze (`api.backblazeb2.com` and the upload and download endpoints Backblaze gives the app). The developer cannot read them.

### Encryption

If you turn on encryption, the passphrase you enter is used to derive an AES-256-GCM key with PBKDF2, on your Mac. Neither the passphrase nor any key is written to disk or sent anywhere. Unlocked keys are held in memory only until you lock them or quit the app, and you unlock them again after every launch.

If iCloud sync is on, each key's identifier and salt are included in `settings.json`, so the same passphrase derives the same key on your other Macs. Neither one is secret: neither reveals your passphrase or your key.

### Apple Photos library access

LumiVault asks for access to your Apple Photos library so it can list your albums and export the photos you import. macOS asks you to grant full access; LumiVault only reads from the library and never changes it. You can revoke access at any time in **System Settings → Privacy & Security → Photos**.

### Tip jar (in-app purchases)

The optional tip jar uses Apple's StoreKit. Payment is handled entirely by Apple. The app receives only a signed transaction confirming the purchase. It never sees your Apple Account, payment method, billing address or any other purchase details.

## Network connections the app makes

LumiVault connects only to:

| Destination | When | Purpose |
| --- | --- | --- |
| Backblaze B2 (`*.backblazeb2.com`) | Only if you turn on B2 | Upload, list, download, verify and delete files in **your** bucket, using **your** credentials |
| Apple iCloud Drive | Only if iCloud sync is on | Sync `catalog.json` and `settings.json` through **your** iCloud account |
| Apple iCloud Keychain | Only if you turn on **Sync credentials via iCloud Keychain** | Sync your B2 credentials to your other Macs |
| Apple Maps | When you view a photo that has location data in the inspector | Show where the photo was taken; MapKit loads map tiles for that area from Apple |
| Apple App Store | Only when you choose a tip jar item | Process the purchase |

LumiVault does not contact any server run by the developer. There is no analytics endpoint, no update server and no "phone home" of any kind.

## Data the developer collects

**None.** The developer of LumiVault runs no service that receives data from the app, and cannot see what you import, which volumes you use, whether you use B2 or encryption, or whether you leave a tip.

If you installed LumiVault from the Mac App Store and have chosen to share analytics with app developers in your Apple settings, Apple may share aggregated, anonymized App Store data (such as downloads and crash counts) with the developer. That is governed by Apple's privacy policy, not by anything the app does.

## Permissions LumiVault uses

The app runs in the macOS App Sandbox and uses only these permissions:

- **Photos library**: to import the albums you choose.
- **Pictures folder**: to store the library and `catalog.json` in `~/Pictures/LumiVault`.
- **Files you select**: to read files you drag in and write to the volumes you add.
- **App-scoped bookmarks**: to remember your volumes between launches.
- **Outgoing network connections**: for Backblaze B2, iCloud, Apple Maps and the App Store, as listed above.
- **iCloud container** (`iCloud.app.lumivault`): for catalog and settings sync, only if iCloud sync is on.

## Children

LumiVault is a general-purpose archiving tool. It is not directed at children under 13, and it does not knowingly collect data from anyone.

## Deleting your data

Nothing is sent to the developer, so there is nothing to ask the developer to delete. To remove LumiVault's data:

- **From your Mac**: delete the app and the `~/Pictures/LumiVault` folder. You can also remove the app's container at `~/Library/Containers/app.lumivault`. To remove B2 credentials, delete the `app.lumivault.credentials` item in Keychain Access; if iCloud Keychain sync was on, this removes it from all your Macs.
- **From iCloud Drive**: delete LumiVault's data from iCloud Drive in Finder, or in **System Settings → Apple Account → iCloud**.
- **From a volume**: delete the photo files, their `.par2` files and the `catalog.json` copy on that volume.
- **From Backblaze B2**: delete files in the Backblaze web console, or with LumiVault's own delete tools.

## Changes to this policy

If this policy changes in a way that affects you, the updated version will be published here with a new effective date, and the change will be noted in the app's release notes.

## Contact

Questions about this policy or LumiVault's privacy practices: open an issue at <https://github.com/wpowiertowski/lumivault.app/issues>.
