# Encrypted offline downloads

Songs saved for offline listening are encrypted on the phone, so a copied file
does not play outside this app on this phone. The full spec (file format, key
rules, what must never change) is in the backend repo:
`docs/features/offline-download-encryption.md`. Both apps write and read the
SAME format; the unit tests in each app use the same vectors, so keep them in
step.

## In short

- AES-256-CTR, one random 32-byte key per install, in the keystore
  (this-device-only, never backed up). Never created over a read error.
- 32-byte header `HLJENC` + version + key id + IV, then ciphertext of the same
  length. A file with no header is an older download and plays as before.
- A finished download is encrypted in place (temp file, then rename). Older
  downloads are encrypted in the background, one at a time; a song the player
  has loaded (current or queued) is skipped and done on a later pass.
- Playback decrypts only the byte range the player asks for, in memory.
- A file encrypted with a key this install does not have is streamed instead.
- Admin switches `offlineEncryptDownloads` / `offlineEncryptMigrate`
  (Settings → App Features) pause the encrypting; they never stop playback of
  files already encrypted.
- Not covered: the silent episode video saved beside the audio stays plain.

## iOS code

- `App/Platform/Downloads/OfflineMediaCrypto.swift`: format, CTR via CommonCrypto.
- `OfflineMediaKeyStore.swift`: Keychain `AfterFirstUnlockThisDeviceOnly`.
- `OfflineMediaVault.swift`: encrypt queue, `settled(_:)` (the player waits for
  an encryption in progress), and `EncryptedMediaLoader`, an
  `AVAssetResourceLoaderDelegate` behind the `hljenc://` scheme.
- `AudioEngine.makePlayerItem`: plays through the vault; a file it cannot
  decrypt is streamed. `DownloadEngine`: encrypt after completion, 20 s after
  launch the older-download pass (3 passes, 3 min apart, for skipped songs).
- `DownloadCatalogStore`: the `Downloads` folder is excluded from iCloud backup.
- Tests: `Tests/Platform/Downloads/OfflineMediaCryptoTests.swift`.
