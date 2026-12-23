import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import QRDropCore

/// Hostile and unlucky conditions: the received file must equal the sent one byte for byte,
/// or the receiver must say that it does not.
final class TransferAttackTests: XCTestCase {
    private func randomData(_ count: Int, seed: UInt64 = 7) -> Data {
        var rng = SplitMix64(seed: seed)
        return Data((0..<count).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
    }

    private func frames(_ data: Data, id: String, name: String = "a.bin", chunk: Int = 64, version: Int = 2) throws -> [String] {
        try TransferSessionAssembler.encodePackets(
            fileName: name, data: data, fileID: id, chunkSize: chunk, protocolVersion: version
        ).map { $0.serialize() }
    }

    private func assemble(_ frames: [String]) -> TransferredFileInfo? {
        var assembler = TransferSessionAssembler()
        for frame in frames {
            if case .completed(let info)? = try? assembler.ingest(frameText: frame) { return info }
        }
        return nil
    }

    // MARK: Byte-for-byte

    func testEdgeSizesRoundTripInEveryFormat() throws {
        for size in [0, 1, 2, 63, 64, 65, 5_000] {
            let data = randomData(size)
            for version in [1, 2] {
                XCTAssertEqual(assemble(try frames(data, id: "edge", version: version))?.data, data, "v\(version) \(size)")
            }
            let encoder = try FountainEncoder(fileName: "a.bin", rawFileData: data, fileID: "edge", blockSize: 64)
            let droplets = encoder.makeDroplets(count: encoder.sourceBlocks).map { $0.serialize() }
            XCTAssertEqual(assemble(droplets)?.data, data, "fountain \(size)")
        }
    }

    /// QRF1 has no "compressed" flag. A file that is itself a DEFLATE stream was inflated by the receiver,
    /// so other bytes than the sent ones arrived although the checksum matched.
    func testQRF1FileThatIsItselfADeflateStreamArrivesUnchanged() throws {
        var tested = 0
        for n in 1...300 {
            let file = try (Data(repeating: 0x61, count: n) as NSData).compressed(using: .zlib) as Data
            guard !DataCompressor.compressWithFlag(file).isCompressed else { continue }
            tested += 1
            XCTAssertEqual(assemble(try frames(file, id: "defl", version: 1))?.data, file, "deflate of \(n) bytes")
        }
        XCTAssertGreaterThan(tested, 10)
    }

    // MARK: Damaged, mixed and hostile frames

    func testTwoInterleavedTransfersBothComplete() throws {
        let a = randomData(1_000, seed: 1), b = randomData(1_000, seed: 2)
        let fa = try frames(a, id: "aaaaaa"), fb = try frames(b, id: "bbbbbb")
        var assembler = TransferSessionAssembler()
        var done: [String: Data] = [:]
        for (x, y) in zip(fa, fb) {
            for frame in [x, y] {
                if case .completed(let info)? = try? assembler.ingest(frameText: frame) { done[info.id] = info.data }
            }
        }
        XCTAssertEqual(done["aaaaaa"], a)
        XCTAssertEqual(done["bbbbbb"], b)
    }

    func testSameFileIDWithOtherContentIsNotMixedIn() throws {
        let a = randomData(640, seed: 1), b = randomData(640, seed: 2)
        let fa = try frames(a, id: "same", version: 1), fb = try frames(b, id: "same", version: 1)
        let mixed = zip(fa, fb).flatMap { [$1, $0] }
        let result = assemble(mixed + mixed)
        XCTAssertNotNil(result)
        XCTAssertTrue(result?.data == a || result?.data == b)
    }

    func testAssemblerRecoversAfterADamagedQRF1Chunk() throws {
        let data = randomData(640)
        var sent = try frames(data, id: "dmg", version: 1)
        let good = sent
        var parts = sent[3].components(separatedBy: "|")
        parts[7] = Data(repeating: 0, count: 64).base64EncodedString()
        sent[3] = parts.joined(separator: "|")
        var assembler = TransferSessionAssembler()
        var sawMismatch = false
        var received: Data?
        for frame in sent + good + good {
            do {
                if case .completed(let info) = try assembler.ingest(frameText: frame) { received = info.data; break }
            } catch TransferReassemblyError.checksumMismatch { sawMismatch = true } catch {}
        }
        XCTAssertTrue(sawMismatch)
        XCTAssertEqual(received, data)
    }

    @MainActor
    func testReceiverRecoversAfterADamagedQRF1Chunk() async throws {
        let data = randomData(640)
        let good = try frames(data, id: "dmg", version: 1)
        var parts = good[3].components(separatedBy: "|")
        parts[7] = Data(repeating: 0, count: 64).base64EncodedString()
        let vm = ReceiverViewModel()
        for (i, frame) in good.enumerated() { vm.processScannedCode(i == 3 ? parts.joined(separator: "|") : frame) }
        await vm.waitForPendingWork()
        XCTAssertNil(vm.completedFile)
        XCTAssertNotNil(vm.errorMessage)
        for frame in good { vm.processScannedCode(frame) }
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, data)
        XCTAssertNil(vm.errorMessage)
    }

    @MainActor
    func testReceiverSurvivesForeignFramesInBetween() async throws {
        let a = randomData(1_000, seed: 1)
        let fa = try frames(a, id: "aaaaaa"), fb = try frames(randomData(9_000, seed: 2), id: "bbbbbb")
        let vm = ReceiverViewModel()
        for (x, y) in zip(fa, fb) { vm.processScannedCode(y); vm.processScannedCode(x) }
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, a)
    }

    @MainActor
    func testForeignFrameDoesNotDiscardAFinishedUnsavedFile() async throws {
        let data = randomData(300)
        let vm = ReceiverViewModel()
        for frame in try frames(data, id: "done") { vm.processScannedCode(frame) }
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, data)
        vm.processScannedCode(try frames(randomData(900), id: "other")[0])
        XCTAssertEqual(vm.completedFile?.data, data)
    }

    /// The sender keeps playing: closing the result sheet must not start receiving the same file again.
    @MainActor
    func testFinishedTransferIsNotReceivedAgainAfterClosingTheSheet() async throws {
        let sent = try frames(randomData(300), id: "done")
        let vm = ReceiverViewModel()
        for frame in sent { vm.processScannedCode(frame) }
        await vm.waitForPendingWork()
        vm.reset()
        for frame in sent { vm.processScannedCode(frame) }
        await vm.waitForPendingWork()
        XCTAssertNil(vm.completedFile)
        XCTAssertFalse(vm.isReceiving)
        // An explicit reset asks for it again.
        vm.reset()
        for frame in sent { vm.processScannedCode(frame) }
        await vm.waitForPendingWork()
        XCTAssertNotNil(vm.completedFile)
    }

    func testImpossibleDeclarationsAreRejected() {
        let name = Data("t.bin".utf8).base64EncodedString()
        let payload = Data("abc".utf8), b64 = payload.base64EncodedString()
        let sha = String(repeating: "ab", count: 32), crc = CRC32.hex(payload)
        // 60,000 chunks of a 3-byte file can never complete.
        XCTAssertNil(TransferPacket.deserialize(from: "QRF1|id1|0|60000|\(name)|3|12345678|\(b64)"))
        XCTAssertNil(TransferPacket.deserialize(from: "QRF2|id1|0|60000|0|\(name)|3|\(sha)|\(crc)|\(b64)"))
        // 2,048 blocks for a 3-byte stream.
        XCTAssertNil(FountainDroplet.deserialize(from: "QRFF|id1|0|2048|3|3|3|4|\(name)|\(sha)|\(crc)|\(b64)"))
        // Stream far longer than the declared file.
        XCTAssertNil(FountainDroplet.deserialize(from: "QRFF|id1|0|2048|3|6144|3|4|\(name)|\(sha)|\(crc)|\(b64)"))
    }

    // MARK: File names

    func testFileNamesStayUsableAndHonest() throws {
        // Longest names: cut to what a file system accepts, keeping the extension.
        for unit in ["가", "👨‍👩‍👧‍👦", "e\u{301}\u{302}\u{303}", "x"] {
            let name = String(repeating: unit, count: 300) + ".pdf"
            let clean = TransferPacket.sanitizeFileName(name)
            XCTAssertLessThanOrEqual(clean.utf8.count, 255, unit)
            XCTAssertTrue(clean.hasSuffix(".pdf"), unit)
            XCTAssertEqual(assemble(try frames(Data([1]), id: "name", name: name))?.name, clean)
        }
        // "invoice\u{202E}fdp.exe" is displayed as "invoiceexe.pdf".
        XCTAssertEqual(TransferPacket.sanitizeFileName("invoice\u{202E}fdp.exe"), "invoicefdp.exe")
        XCTAssertEqual(TransferPacket.sanitizeFileName("a\u{85}b\u{2066}c.txt"), "abc.txt")
        XCTAssertEqual(TransferPacket.sanitizeFileName("/etc/passwd"), "passwd")
        XCTAssertEqual(TransferPacket.sanitizeFileName("사진 1.heic"), "사진 1.heic")
    }

    // MARK: Sender

    @MainActor
    private func waitUntilPrepared(_ vm: SenderViewModel) async throws {
        for _ in 0..<600 where vm.isProcessingFile { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(vm.isProcessingFile)
        vm.stopPlayback()
    }

    @MainActor
    private func sentFrames(_ vm: SenderViewModel) -> [String] {
        guard let source = vm.frameSource else { return [] }
        return (0..<source.minimumFrameCount).map { source.frame(at: $0) }
    }

    private func pngImage(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// Photos were silently scaled to 1000 pixels and re-encoded as JPEG under the old name.
    @MainActor
    func testImageIsSentUnchanged() async throws {
        let png = try pngImage(width: 1_600, height: 1_200)
        let vm = SenderViewModel()
        vm.prepareFile(name: "scan.png", data: png)
        try await waitUntilPrepared(vm)
        let received = try XCTUnwrap(assemble(sentFrames(vm)))
        XCTAssertEqual(received.data, png)
        XCTAssertEqual(received.name, "scan.png")
    }

    @MainActor
    func testLastChosenFileWins() async throws {
        let vm = SenderViewModel()
        vm.prepareFile(name: "slow.bin", data: randomData(60_000))
        vm.prepareFile(name: "fast.txt", data: Data("fast".utf8))
        try await waitUntilPrepared(vm)
        try await Task.sleep(for: .seconds(2))
        vm.stopPlayback()
        XCTAssertEqual(assemble(sentFrames(vm))?.name, "fast.txt")
    }

    /// 1500 Korean characters are 4500 bytes, more than any QR code holds: the page stayed blank.
    @MainActor
    func testLongKoreanTextFitsItsPagesAndKeepsWhitespace() {
        let vm = SenderViewModel()
        let text = "  " + String(repeating: "오프라인 전송 시험 문장입니다. ", count: 300) + "\n"
        vm.directTextInput = text
        XCTAssertGreaterThan(vm.totalPages, 1)
        for _ in 0..<vm.totalPages {
            XCTAssertNotNil(vm.currentQRImage, "page \(vm.currentPageIndex)")
            vm.nextPage()
        }
        XCTAssertEqual(vm.textPages.joined(), text)
    }

    func testFountainEncoderRefusesWhatNoReceiverAccepts() {
        XCTAssertThrowsError(try FountainEncoder(fileName: "a", rawFileData: randomData(40_000), blockSize: 16))
    }

    // MARK: Encryption

    private func encrypted(_ data: Data, id: String) throws -> [String] {
        try TransferSessionAssembler.encodePackets(
            fileName: "s.bin", data: data, fileID: id, chunkSize: 64, passphrase: "pw").map { $0.serialize() }
    }

    /// Two encrypted senders in view must not cancel each other's decryption forever.
    @MainActor
    func testTwoEncryptedTransfersInViewStillFinish() async throws {
        let a = randomData(600, seed: 1), b = randomData(600, seed: 2)
        let fa = try encrypted(a, id: "aaaaaa"), fb = try encrypted(b, id: "bbbbbb")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "pw"
        for _ in 0..<40 where vm.completedFile == nil {
            for (x, y) in zip(fa, fb) {
                vm.processScannedCode(x)
                vm.processScannedCode(y)
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        XCTAssertTrue(vm.completedFile?.data == a || vm.completedFile?.data == b)
    }

    @MainActor
    func testCorrectedPassphraseNeedsNoNewScan() async throws {
        let data = randomData(600)
        let sent = try encrypted(data, id: "secret")
        let vm = ReceiverViewModel()
        for frame in sent { vm.processScannedCode(frame) }
        XCTAssertTrue(vm.needsPassphrase)
        vm.decryptionPassphrase = "wrong"
        vm.finalizeIfReady()
        await vm.waitForPendingWork()
        XCTAssertTrue(vm.needsPassphrase)
        XCTAssertNil(vm.completedFile)
        // Further frames do not repeat the slow derivation with a passphrase known to be wrong.
        for frame in sent { vm.processScannedCode(frame) }
        XCTAssertFalse(vm.isDecrypting)
        vm.decryptionPassphrase = "pw"
        vm.finalizeIfReady()
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, data)
        XCTAssertNil(vm.errorMessage)
    }

    func testEveryEncryptedTransferHasItsOwnSaltNonceAndCiphertext() throws {
        let data = Data(repeating: 1, count: 100)
        let envelopes = try (0..<3).map { _ in
            try EncryptedPayloadEnvelope.fromBinary(.init(EncryptedPayloadEnvelope.packBinary(plaintext: data, passphrase: "pw")))
        }
        XCTAssertEqual(Set(envelopes.map(\.salt)).count, 3)
        XCTAssertEqual(Set(envelopes.map(\.nonce)).count, 3)
        XCTAssertEqual(Set(envelopes.map(\.ciphertext)).count, 3)
    }

    func testEmptyPassphraseIsRefusedInsteadOfSendingInTheClear() {
        XCTAssertThrowsError(try TransferSessionAssembler.encodePackets(fileName: "a", data: Data([1]), passphrase: ""))
        XCTAssertThrowsError(try FountainEncoder(fileName: "a", rawFileData: Data([1]), passphrase: ""))
    }

    /// Typing a passphrase while a file plays must stop the unencrypted frames at once.
    @MainActor
    func testPassphraseTypedWhilePlayingStopsUnencryptedFrames() async throws {
        let data = randomData(500)
        let vm = SenderViewModel()
        vm.prepareFile(name: "a.bin", data: data)
        await vm.waitForPreparation()
        XCTAssertTrue(vm.isPlaying)
        vm.passphrase = "pw"
        XCTAssertFalse(vm.isPlaying)
        XCTAssertNil(vm.currentQRImage)
        XCTAssertTrue(vm.needsPreparation)
        vm.startPlayback()
        XCTAssertFalse(vm.isPlaying)
        vm.prepareAgain()
        await vm.waitForPreparation()
        vm.stopPlayback()
        XCTAssertEqual(vm.frameSource?.isEncrypted, true)
        var assembler = TransferSessionAssembler()
        var received: Data?
        for frame in sentFrames(vm) {
            if case .completed(let file) = try assembler.ingest(frameText: frame, passphrase: "pw") { received = file.data }
        }
        XCTAssertEqual(received, data)
    }

    // MARK: Memory and flooding

    func testInventedTransfersDoNotPushOutARealOne() throws {
        let data = randomData(1_000)
        let real = try frames(data, id: "real")
        var assembler = TransferSessionAssembler()
        var received: Data?
        for (i, frame) in real.enumerated() {
            for n in 0..<5 {
                _ = try? assembler.ingest(frameText: try frames(randomData(900, seed: UInt64(i * 5 + n)), id: "x\(i)-\(n)")[0])
            }
            if case .completed(let file)? = try? assembler.ingest(frameText: frame) { received = file.data }
        }
        XCTAssertEqual(received, data)
    }

    func testChunksCannotExceedTheDeclaredSize() throws {
        var assembler = TransferSessionAssembler()
        let sha = String(repeating: "ab", count: 32)
        var stored = 0
        for index in 0..<60 {
            let packet = TransferPacket(
                fileID: "big", chunkIndex: index, totalChunks: 60, fileName: "a", originalSize: 100,
                sha256Prefix: sha, payloadData: Data(repeating: 1, count: 16_000), protocolVersion: 2, flags: [])
            _ = try? assembler.ingestPacket(packet)
            stored = assembler.receivedChunks.values.reduce(0) { $0 + $1.count }
        }
        XCTAssertLessThanOrEqual(stored, 164)
    }

    // MARK: Sender and receiver details

    @MainActor
    func testOversizedFileIsRefusedWithAMessage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qrdrop-\(UUID().uuidString)")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 200 << 20)
        try handle.close()
        let vm = SenderViewModel()
        vm.processFile(at: url)
        await vm.waitForPreparation()
        XCTAssertFalse(vm.hasFile)
        XCTAssertNil(vm.frameSource)
        XCTAssertEqual(vm.errorMessage?.contains("너무 큽니다"), true)
    }

    @MainActor
    func testShrunkenPhotoIsNamedForWhatItIs() async throws {
        let vm = SenderViewModel()
        vm.shrinksPhotos = true
        vm.prepareFile(name: "scan.png", data: try pngImage(width: 6_000, height: 4_000))
        await vm.waitForPreparation()
        vm.stopPlayback()
        let received = try XCTUnwrap(assemble(sentFrames(vm)))
        XCTAssertEqual(received.name, "scan.jpg")
        XCTAssertEqual(received.data.prefix(2), Data([0xFF, 0xD8]))
    }

    @MainActor
    func testSwitchingToTextStopsFileFrames() async throws {
        let vm = SenderViewModel()
        vm.prepareFile(name: "a.bin", data: randomData(3_000))
        await vm.waitForPreparation()
        vm.inputMode = .text
        XCTAssertFalse(vm.isPlaying)
        XCTAssertEqual(vm.textPages.count, 1)
        vm.inputMode = .file
        XCTAssertTrue(vm.hasFile)
        XCTAssertNotNil(vm.currentQRImage)
    }

    @MainActor
    func testReceiverShowsPlainTextButNotDuringATransfer() throws {
        let vm = ReceiverViewModel()
        vm.processScannedCode("QRF2|broken")
        XCTAssertNil(vm.scannedText)
        vm.processScannedCode("안녕하세요")
        XCTAssertEqual(vm.scannedText, "안녕하세요")
        vm.processScannedCode(try frames(randomData(900), id: "file")[0])
        XCTAssertNil(vm.scannedText)
        vm.processScannedCode("poster in the background")
        XCTAssertNil(vm.scannedText)
        XCTAssertTrue(vm.isReceiving)
    }

    func testTextPreviewIsShortAndNeverCutsACharacter() {
        func preview(_ data: Data) -> String? {
            TransferredFileInfo(id: "a", name: "a", size: data.count, data: data, transferDuration: 1).textPreview()
        }
        XCTAssertEqual(preview(Data("짧은 글".utf8)), "짧은 글")
        XCTAssertNil(preview(Data([0xFF, 0xFE, 0x00])))
        let long = preview(Data(("a" + String(repeating: "가", count: 100_000)).utf8))
        XCTAssertLessThan(long?.utf8.count ?? .max, 4_200)
    }

    // MARK: Saving

    func testSavingNeverReplacesAFileOrLeavesTheFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("qrdrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outside = folder.appendingPathComponent("outside")
        try Data("keep".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.txt"), withDestinationURL: outside)

        let first = try ReceivedFileStore.save(Data([1]), named: "../../a.txt", in: folder)
        let second = try ReceivedFileStore.save(Data([2]), named: "a.txt", in: folder)
        XCTAssertEqual(first.lastPathComponent, "a.txt")
        XCTAssertEqual(second.lastPathComponent, "a (2).txt")
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
        XCTAssertEqual(first.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(try ReceivedFileStore.save(Data([3]), named: "link.txt", in: folder).lastPathComponent, "link (2).txt")
        XCTAssertEqual(try Data(contentsOf: outside), Data("keep".utf8))

        for name in [String(repeating: "가", count: 300) + ".pdf", "a." + String(repeating: "x", count: 253)] {
            for _ in 0..<2 { XCTAssertNoThrow(try ReceivedFileStore.save(Data(), named: name, in: folder)) }
        }

        let copy = try ReceivedFileStore.temporaryCopy(
            of: TransferredFileInfo(id: "a", name: "b.txt", size: 1, data: Data([9]), transferDuration: 1))
        XCTAssertEqual(try Data(contentsOf: copy), Data([9]))
        ReceivedFileStore.removeTemporaryCopy(copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
    }

    // MARK: Screen

    @MainActor
    private final class FakeScreen: ScreenControlling {
        var brightness: Double? = 0.3
        var staysAwake = false
    }

    @MainActor
    func testScreenSettingsAreRestored() {
        let screen = FakeScreen()
        let keeper = ScreenKeeper(screen: screen)
        keeper.begin("receiver", bright: false)
        XCTAssertEqual(screen.brightness, 0.3)
        keeper.begin("sender", bright: true)
        keeper.begin("sender", bright: true)
        XCTAssertEqual(screen.brightness, 1)
        keeper.end("receiver")
        XCTAssertTrue(screen.staysAwake)
        keeper.end("sender")
        keeper.end("sender")
        XCTAssertEqual(screen.brightness, 0.3)
        XCTAssertFalse(screen.staysAwake)

        // The user turned the brightness down during the transfer: that stays.
        keeper.begin("sender", bright: true)
        screen.brightness = 0.6
        keeper.end("sender")
        XCTAssertEqual(screen.brightness, 0.6)
    }
}
