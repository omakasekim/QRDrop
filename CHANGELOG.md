# Changelog

All notable changes to `QRDrop` are documented in this file.

## [0.5.0] - 2026-12-24

### Fixed: wrong or lost files
- Photos (`.jpg`, `.jpeg`, `.png`, `.heic`) were silently scaled to 1000 pixels and re-encoded as JPEG under their old name. Every file is now sent unchanged. Shrinking is an option, off by default, and names the result `.jpg`.
- A `QRF1` transfer of a small file that is itself valid DEFLATE arrived as other bytes and was reported as intact, or failed. A stream as long as the file is now never inflated.
- One damaged `QRF1` chunk, or any checksum mismatch, blocked a transfer until a manual reset. The collected data is now discarded with a message and read again.
- A frame of another transfer threw away all progress, so two senders in view never finished. Each transfer is now collected separately, and going back to one continues it. Frames that share a file ID but differ in checksum, flags or size are no longer mixed.
- A frame of another transfer discarded a finished file that was not saved yet. Closing the result started receiving the same file again.
- The macOS app could only read user-selected files, so saving a received file was not permitted by the sandbox. On iOS, "Save to file" only wrote a temporary copy; it now opens the Files exporter.
- Long texts: only the first page could be reached, pages with more than 2,331 bytes (about 780 Korean characters) stayed blank, and surrounding whitespace was removed.
- Choosing a second file while the first was being prepared could show the first one.
- `FountainEncoder` produced frames that every receiver rejects when a file needed more than 2,048 blocks. Encoders now refuse files, chunk sizes and file IDs no receiver accepts.
- Names over 255 bytes are shortened at a character boundary and keep their extension. Before, a long name could make every frame invalid.
- `qrdrop decode` stopped at the first damaged frame. It now skips it and says so. `qrdrop encode` used the same file ID for every transfer; it is random now.

### Security
- The app had no way to enter a passphrase, although the README promised encryption. Sender and receiver now have one. Typing it while a file plays stops the unencrypted frames at once, and a wrong passphrase can be corrected without scanning again.
- An empty `--passphrase ""` sent the data unencrypted. It is now an error.
- `qrdrop encode --v1 --passphrase` made frames that no receiver can open, because `QRF1` cannot mark data as encrypted. It is now an error.
- Received names lose C1 control characters and bidirectional marks that could disguise an extension. Saving never replaces an existing file under a name the sender chose.
- Frames that declare more chunks or a longer stream than the file can have are rejected, and collected data is limited by the declared size.
- The README states what a camera filming the screen learns: everything without a passphrase, and the file name and size even with one.

### Changed
- The app sends `QRFF` fountain frames up to about 1.3 MB and `QRF2` frames in changing order above that, instead of `QRF1` in a fixed loop. Receivers need v0.2.0 or later (v0.4.0 for encrypted transfers). v0.4.1 decodes the new sequence.
- After the first pass the sender prefers droplets that combine many blocks. With 25 % loss, a 1 MB transfer needs 1,589 frames read for 1,539 blocks.
- Frames are drawn one at a time off the main thread instead of all in advance (about 1 MB of memory each).
- The fountain decoder uses bit sets.

### Added
- The receiver shows the text of ordinary QR codes with a copy button. It never opens links.
- The screen stays on during a transfer. On iOS it is bright while sending, and both settings are restored afterwards.
- Camera messages for denied, restricted and missing cameras, with a button that opens Settings.
- Expected minimum duration, `qrdrop decode --output-dir`, and `qrdrop benchmark --optical`, which draws, blurs and reads real QR images.

## [0.4.1] - 2026-12-22

### Fixed
- The receiver ran the PBKDF2 key derivation (about 0.2 s), checksum and decompression on the main thread when a transfer finished, so the camera preview and UI froze for that time. `ReceiverViewModel` now runs them in a background task (`ReceivedStreamFinalizer.finalizeInBackground`) and publishes the result back on the main actor. While it runs, `isDecrypting` is true and the status reads "복호화 중…" (Decrypting…) next to a spinner.
- The work is cancelled and its result discarded when the receiver is reset, a new transfer starts, or the receiver view disappears. When the view comes back, `finalizeIfReady()` restarts it if every chunk is already in.
- Fountain droplets that kept arriving after a transfer was reconstructed started the whole decrypt again for each droplet. They are now ignored while a decrypt is running and once the file is complete.

### Tests
- Added `ReceiverAsyncFinalizeTests`: the last chunk returns before decryption and shows the decrypting state, success and wrong-passphrase results are published afterwards, a missing passphrase fails without background work, reset and a new transfer during decryption discard the result, cancel-then-resume completes, late fountain droplets do not start a second decrypt, and the async finalizer API (success, wrong passphrase, checksum mismatch, cancellation).

## [0.4.0] - 2026-12-22

### Security
- Passphrase encryption now uses a slow password KDF. Before this release the `QRE1` envelope ran plain HKDF-SHA256 over the passphrase, so weak passphrases could be brute-forced quickly. New transfers derive the key with PBKDF2-HMAC-SHA256 (CommonCrypto `CCKeyDerivationPBKDF`, 1,000,000 iterations by default, fresh 16-byte random salt per transfer), then HKDF-SHA256 for context separation. One derivation takes about 156-176 ms on an Apple M4. Apple frameworks do not offer scrypt or Argon2id, and no third-party crypto was added.
- Receivers accept header iteration counts only between 100,000 and 4,000,000 and reject anything else (`kdfParametersOutOfBounds`) before running the KDF. Unknown KDF identifiers are rejected (`unsupportedKDF`).
- Envelope salts and nonces now come from `SecRandomCopyBytes`.

### Changed (format)
- New envelope format `QRE2`. String: `QRE2|p1|<iterations>|<salt>|<nonce>|<tag>|<ciphertext>`. Binary: `[4B "QRE2"][1B KDF id 0x01][4B iterations, big-endian][16B salt][12B nonce][16B tag][ciphertext]`. The KDF id, iteration count, salt and nonce are bound into the AES-GCM AAD, so editing the header or relabelling a `QRE2` body as `QRE1` fails authentication.
- Every new encrypted transfer (`QRF2` packets, `QRFF` fountain droplets, `qrdrop encrypt`) writes `QRE2`. `QRPayloadInspector` reports `qre2` for new envelopes and `qre1` for legacy ones; the CLI JSON `format` field reports the envelope's actual format.

### Backward compatibility
- `QRE1` envelopes and encrypted transfers made by v0.2.x-v0.3.x still decrypt (verified against fixtures produced by the v0.3.0 CLI). Nothing writes `QRE1` any more. Receivers on v0.3.0 or older cannot open `QRE2` transfers, so update both sides.

### Tests
- Added `PasswordKDFTests`: v0.3.0 `QRE1` envelope and encrypted `QRF2` packet fixtures, `QRE2` round trip (envelope, binary container, packet pipeline), wrong passphrase and context, salt and iteration tampering, unknown KDF id, downgrade to `QRE1`, iteration bounds (rejected with no KDF work), the RFC 7914 PBKDF2-HMAC-SHA256 vector, and a timing measurement. 23 tests total.

## [0.3.0] - 2026-12-22

### Security
- `DataCompressor.decompressBounded` inflated the whole zlib stream with `NSData.decompressed` before checking its size, so a small hostile transfer declaring a 1 MiB file could force the receiver to allocate hundreds of MiB (768 MiB measured for a 768 MiB zero bomb). It now streams through `compression_stream` and stops as soon as the output exceeds the declared size; peak memory growth for the same case stays under 64 MiB. Valid payloads and the QRF1 uncompressed fallback behave as before.

### Changed
- CI now builds the Swift package and runs `swift test` on macOS.

### Tests
- Added `DecompressionBombTests` (bomb rejection with a peak-RSS bound, round trip, size mismatch, truncated stream, QRF1 pass-through); 15 tests total.

## [0.2.0] - 2026-11-20

### Added
- **Protocol v2 (`QRF2`) with Per-Frame CRC32 and 64-Hex SHA-256**: Added `QRF2` frame serialization and deserialization (`TransferPacket.serializeV2()`) carrying `PacketFlags`, a full 64-character SHA-256 stream digest, and an 8-character IEEE 802.3 `CRC32` per-chunk checksum while preserving backward compatibility with `QRF1`.
- **Luby Transform (LT) Fountain Erasure Coding (`QRFF`)**: Added `FountainEncoder`, `FountainDecoder`, and `FountainDroplet` with deterministic `SplitMix64` degree/block sampling and incremental GF(2) Gauss-Jordan elimination so arbitrary out-of-order droplet subsets recover payloads under simulated frame loss.
- **Authenticated Encrypted Payload Envelope (`QRE1`)**: Added `EncryptedPayloadEnvelope` combining `HKDF<SHA256>` key derivation (16-byte random salt and domain-separated context info) with `AES.GCM` 256-bit authenticated encryption (12-byte nonce, 16-byte authentication tag, and header/context AAD binding) in both pipe-delimited string (`QRE1|...`) and compact binary container formats.
- **Structured QR Payload Encoders, Parsers, and Inspector**: Added `WiFiPayload` (`WIFI:`), `VCardPayload` (`BEGIN:VCARD` v3.0), `URIPayload` (with scheme whitelist and dangerous scheme rejection), and `QRPayloadInspector` for unified classification across `qrf1`, `qrf2`, `qrff`, `qre1`, `wifi`, `vcard`, `uri`, and `text`.
- **Hostile-Input Hardening and Out-of-Order Session Assembler**: Added `TransferSessionAssembler`, filename path-traversal and control-character sanitization (`TransferPacket.sanitizeFileName`), bounded zlib decompression (`DataCompressor.decompressBounded`), and strict chunk index/size validation.
- **SwiftPM Package, `qrdrop` CLI, and Automated Test Suite**: Added `Package.swift` exposing `QRDropCore`, the `qrdrop` command-line tool (`encode`, `decode`, `encrypt`, `decrypt`, `payload`, `benchmark`), and 13 automated XCTest suites in `Tests/QRDropTests`.

## [0.1.0] - 2026-03-01

### Added
- Initial macOS and iOS SwiftUI optical QR file and text transfer application (`QRF1` framing, zlib compression, CoreImage QR generator, and AVFoundation/Vision camera scanner).
