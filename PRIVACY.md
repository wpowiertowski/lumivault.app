# Privacy Policy

**Effective date:** December 13, 2026
**Applies to:** LumiVault for macOS (bundle identifier `app.lumivault`), including the Mac App Store release

LumiVault is a local-first photo archiving app. Your photos, their metadata and your credentials stay on your own devices and in services you control yourself. This policy describes exactly what the app does and does not do with your data.

## Short version

- LumiVault does not collect, transmit or share any personal information with the developer.
- There is no analytics, telemetry, crash reporting, advertising or third-party SDK of any kind.
- Your photos stay on your Mac and on external drives you choose. They go to your own Backblaze B2 bucket only if you turn on B2 uploads. Your catalog and settings go to your own iCloud only if you turn iCloud sync on.
- The developer never sees your photos, your catalog, your B2 credentials, your encryption passphrase or your payment information.

## Data the app handles

### Photos and metadata

When you import an album, LumiVault reads photos and videos from your Apple Photos library, or from files you drag in or choose, along with their metadata (EXIF, including location if the photo has it, and file dates). It computes SHA-256 and perceptual hashes and generates PAR2 error-correction data, all on your Mac. LumiVault never modifies or deletes anything in your Apple Photos library.

Imported photos and videos are written to:

- the external volumes you add in **Settings → Volumes**;
- your own Backblaze B2 bucket, only if you turn on **Enable B2 cloud uploads** in **Settings → B2**;
- or, when an import has no reachable volume selected and doesn't upload to B2, the library folder `~/Pictures/LumiVault` on your Mac.

The app also keeps a local database (photo, album and volume records, Photos asset and album identifiers, perceptual hashes and storage locations) and a thumbnail cache inside its own sandbox container on your Mac.

An index of your archive, `catalog.json`, is written to `~/Pictures/LumiVault`. It lists album names, dates, file names, sizes, media types, hashes, PAR2 file names, B2 file IDs, records of deleted photos (album, date and hash) and, for encrypted files, the encryption key ID and nonce. It contains no EXIF or location data. If iCloud sync is on, it is synced through your own iCloud Drive container (`iCloud.app.lumivault`). A backup copy is also written to each of your volumes and, if B2 uploads are on, to your B2 bucket. The catalog itself is not encrypted, even when file encryption is on.

### Settings sync (iCloud)

If iCloud sync is on, a `settings.json` document is synced through the same iCloud container so your preferences follow you across your Macs. It contains only configuration:

- import preferences (format, JPEG quality, maximum dimension, near-duplicate detection, PAR2 redundancy);
- whether B2 is on, your bucket name, and whether B2 credentials sync through iCloud Keychain;
- whether encryption is on, and the key identifier and PBKDF2 salt of each encryption key your Macs use;
- the names and identifiers of the volumes registered on each Mac.

It never contains photos, thumbnails, your B2 application key, your encryption passphrase or any encryption key.

### Backblaze B2 credentials

If you set up B2, your B2 application key ID and key are stored in the macOS Keychain. By default that Keychain item stays on your Mac. You can turn on **Sync credentials via iCloud Keychain** in **Settings → B2** (off by default) so your other Macs can use B2 without entering the key again. That sync is handled entirely by Apple.

Turning off **Enable B2 cloud uploads** stops all uploads but keeps your saved credentials, which LumiVault still uses to show, restore and delete files already in your bucket. To remove them, see Deleting your data.

The credentials are sent only to Backblaze (`api.backblazeb2.com` and the servers Backblaze assigns to your account). The developer cannot read them.

### Encryption

If you turn on encryption, the passphrase you enter is used to derive an AES-256-GCM key with PBKDF2, on your Mac. With encryption on, a new album's photos and videos are encrypted before they are stored or uploaded; a Photos import lets you turn that off for its new albums while your key is unlocked. Photos added to an existing album follow how that album is stored: if at least half of its photos are encrypted (counting only the photos filed in that album alone, when it has any), new ones are encrypted too, and otherwise they stay unencrypted. A photo already archived encrypted stays encrypted in every album you add it to. The exceptions:

- files larger than 2 GB (in practice, large videos) are archived unencrypted, and the app warns you when it happens;
- a photo already archived unencrypted keeps its unencrypted copies when you add it to another album;
- a photo archived encrypted by an older version, which didn't record its key, can't be added to another album.

Your key is locked after every launch until you unlock it. While it's locked, photos that are to be encrypted (for an encrypted album, or a new one with encryption on) wait, or are refused, and photos already archived encrypted are left out of other albums, until you unlock it (or their key): none of them is archived unencrypted instead.

The catalog and the thumbnail cache are not encrypted.

Neither the passphrase nor any key is written to disk or sent anywhere. Unlocked keys are held in memory only until you lock them or quit the app, and you unlock them again after every launch.

If iCloud sync is on, each key's identifier and salt are included in `settings.json`, so the same passphrase derives the same key on your other Macs. Neither one is secret: neither reveals your passphrase or your key. As with any passphrase-based encryption, choose a strong passphrase.

### Apple Photos library access

LumiVault asks for access to your Apple Photos library so it can list your albums and export the photos you import. macOS asks you to grant full access; LumiVault only reads from the library and never changes it. You can revoke access at any time in **System Settings → Privacy & Security → Photos**.

### Tip jar (in-app purchases)

The optional tip jar uses Apple's StoreKit. Payment is handled entirely by Apple. The app receives only a signed transaction confirming the purchase. It never sees your Apple Account, payment method, billing address or any other purchase details.

## Network connections the app makes

LumiVault connects only to:

| Destination | When | Purpose |
| --- | --- | --- |
| Backblaze B2 (`api.backblazeb2.com` and the servers Backblaze assigns to your account) | Uploads only while B2 uploads are on; downloads and deletes whenever you view, restore or delete files stored there | Upload, list, download, verify and delete files in **your** bucket, using **your** credentials |
| Apple iCloud Photos | When you import or re-sync an album whose originals are stored only in iCloud | Apple Photos downloads the originals from **your** iCloud Photos library |
| Apple iCloud Drive | Only if iCloud sync is on | Sync `catalog.json` and `settings.json` through **your** iCloud account |
| Apple iCloud Keychain | Only if you turn on **Sync credentials via iCloud Keychain** | Sync your B2 credentials to your other Macs |
| Apple Maps | When you view a photo that has location data in the inspector | Show where the photo was taken; MapKit loads map tiles for that area from Apple |
| Apple App Store | When you open **Settings → Support**, and when you buy a tip | Show tip prices and process the purchase |

LumiVault does not contact any server run by the developer. There is no analytics endpoint, no update server and no "phone home" of any kind.

## Data the developer collects

**None.** The developer of LumiVault runs no service that receives data from the app, and cannot see what you import, which volumes you use, whether you use B2 or encryption, or whether you leave a tip.

If you installed LumiVault from the Mac App Store and have chosen to share analytics with app developers in your Apple settings, Apple may share aggregated, anonymized App Store data (such as downloads and crash counts) with the developer. That is governed by Apple's privacy policy, not by anything the app does.

## Permissions LumiVault uses

The app runs in the macOS App Sandbox and uses only these permissions:

- **Photos library**: to import the albums you choose.
- **Pictures folder**: to store the library and `catalog.json` in `~/Pictures/LumiVault`.
- **Files you select**: to read files you drag in or choose, and to write to the volumes and export folders you choose.
- **App-scoped bookmarks**: to remember your volumes between launches.
- **Outgoing network connections**: for Backblaze B2 and map display, as listed above.
- **iCloud container** (`iCloud.app.lumivault`): for catalog and settings sync, only if iCloud sync is on.

## Children

LumiVault is a general-purpose archiving tool. It is not directed at children under 13, and it does not knowingly collect data from anyone.

## Deleting your data

Nothing is sent to the developer, so there is nothing to ask the developer to delete. To remove LumiVault's data:

- **From your Mac**: delete the app and the `~/Pictures/LumiVault` folder, then delete the app's container at `~/Library/Containers/app.lumivault`, which holds the local database and thumbnail cache (deleting the app doesn't remove it). To remove B2 credentials, delete the `app.lumivault.credentials` item in Keychain Access; if iCloud Keychain sync was on, this removes it from all your Macs.
- **From iCloud**: LumiVault's catalog and settings don't appear in iCloud Drive in Finder. Delete them in **System Settings**: open your iCloud storage settings, choose LumiVault, and delete its data.
- **From a volume**: delete the photo files, their `.par2` files, and the `catalog.json` copy and its sidecar files on that volume.
- **From Backblaze B2**: delete files in the Backblaze web console, or with LumiVault's own delete tools.

## Changes to this policy

If this policy changes in a way that affects you, the updated version will be published here with a new effective date, and the change will be noted in the app's release notes.

## Contact

Questions about this policy or LumiVault's privacy practices: open an issue at <https://github.com/wpowiertowski/lumivault.app/issues>.
