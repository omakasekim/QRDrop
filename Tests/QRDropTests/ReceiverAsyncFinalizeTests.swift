import XCTest
@testable import QRDropCore

/// v0.4.1: the receiver decrypts (PBKDF2, ~0.2 s) off the main actor, shows a
/// decrypting state meanwhile, and drops the result if it is reset or the view
/// goes away.
final class ReceiverAsyncFinalizeTests: XCTestCase {
    private let payload = Data(String(repeating: "async receiver finalize test\n", count: 40).utf8)

    private func encryptedPackets(_ fileID: String, passphrase: String = "pw") throws -> [String] {
        try TransferSessionAssembler.encodePackets(
            fileName: "async.txt", data: payload, fileID: fileID, chunkSize: 120, passphrase: passphrase
        ).map { $0.serializeV2() }
    }

    /// Feeds packets until the receiver starts finalizing; returns how many it used.
    @MainActor
    private func feedUntilFinalizing(_ vm: ReceiverViewModel, _ codes: [String]) -> Int {
        for (i, code) in codes.enumerated() {
            vm.processScannedCode(code)
            if vm.isDecrypting || vm.completedFile != nil || vm.errorMessage != nil {
                return i + 1
            }
        }
        return codes.count
    }

    @MainActor
    func testLastChunkReturnsBeforeDecryptAndShowsDecryptingState() async throws {
        let codes = try encryptedPackets("asy001")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "pw"
        XCTAssertEqual(feedUntilFinalizing(vm, codes), codes.count)

        // processScannedCode returned without running PBKDF2 on the main actor.
        XCTAssertTrue(vm.isDecrypting)
        XCTAssertNil(vm.completedFile)
        XCTAssertEqual(vm.statusMessage, "복호화 중…")

        await vm.waitForPendingWork()
        XCTAssertFalse(vm.isDecrypting)
        XCTAssertEqual(vm.completedFile?.data, payload)
        XCTAssertEqual(vm.completedFile?.name, "async.txt")
        XCTAssertTrue(vm.showCompletionSheet)
        XCTAssertNil(vm.errorMessage)
    }

    @MainActor
    func testWrongPassphraseErrorIsPublishedAfterBackgroundWork() async throws {
        let codes = try encryptedPackets("asy002")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "wrong"
        _ = feedUntilFinalizing(vm, codes)
        XCTAssertTrue(vm.isDecrypting)
        await vm.waitForPendingWork()
        XCTAssertFalse(vm.isDecrypting)
        XCTAssertNil(vm.completedFile)
        XCTAssertEqual(vm.statusMessage, "복호화 실패")
    }

    @MainActor
    func testMissingPassphraseFailsWithoutBackgroundWork() async throws {
        let codes = try encryptedPackets("asy003")
        let vm = ReceiverViewModel()
        _ = feedUntilFinalizing(vm, codes)
        XCTAssertFalse(vm.isDecrypting)
        XCTAssertEqual(vm.statusMessage, "복호화 패스프레이즈 필요")
    }

    @MainActor
    func testResetDuringDecryptDiscardsResult() async throws {
        let codes = try encryptedPackets("asy004")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "pw"
        _ = feedUntilFinalizing(vm, codes)
        XCTAssertTrue(vm.isDecrypting)
        vm.reset()
        XCTAssertFalse(vm.isDecrypting)
        // Give the cancelled work ample time to finish; it must not publish.
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertNil(vm.completedFile)
        XCTAssertFalse(vm.showCompletionSheet)
        XCTAssertNil(vm.activeFileID)
    }

    @MainActor
    func testNewTransferDuringDecryptDiscardsOldResult() async throws {
        let first = try encryptedPackets("asy005")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "pw"
        _ = feedUntilFinalizing(vm, first)
        XCTAssertTrue(vm.isDecrypting)
        // A packet of another transfer arrives mid-decrypt.
        let second = try encryptedPackets("asy006")
        vm.processScannedCode(second[0])
        XCTAssertEqual(vm.activeFileID, "asy006")
        // The new transfer may already be complete (one chunk) and decrypting
        // itself; the old transfer's result must never be published.
        await vm.waitForPendingWork()
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertNotEqual(vm.completedFile?.id, "asy005")
        XCTAssertEqual(vm.activeFileID, "asy006")
    }

    @MainActor
    func testCancelWhenViewGoesAwayThenFinalizeOnReturn() async throws {
        let codes = try encryptedPackets("asy007")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "pw"
        _ = feedUntilFinalizing(vm, codes)
        vm.cancelPendingWork() // ReceiverView.onDisappear
        XCTAssertFalse(vm.isDecrypting)
        await vm.waitForPendingWork()
        XCTAssertNil(vm.completedFile)

        vm.finalizeIfReady() // ReceiverView.onAppear
        XCTAssertTrue(vm.isDecrypting)
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, payload)
    }

    @MainActor
    func testFountainDropletsAfterReconstructionDoNotStartSecondDecrypt() async throws {
        let encoder = try FountainEncoder(
            fileName: "f.txt", rawFileData: payload, fileID: "asy008", blockSize: 100, passphrase: "pw")
        let codes = encoder.makeDroplets(count: encoder.sourceBlocks + 20).map { $0.serialize() }
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "pw"
        let used = feedUntilFinalizing(vm, codes)
        XCTAssertTrue(vm.isDecrypting)
        for code in codes[used...] {
            vm.processScannedCode(code)
        }
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, payload)
        // Later droplets of a finished transfer are ignored.
        for code in codes.suffix(3) {
            vm.processScannedCode(code)
        }
        XCTAssertFalse(vm.isDecrypting)
    }

    func testFinalizerBackgroundAPI() async throws {
        let compressed = DataCompressor.compress(payload)
        let packed = try EncryptedPayloadEnvelope.packBinary(plaintext: compressed, passphrase: "pw", context: "ctx")
        let finalizer = ReceivedStreamFinalizer(
            stream: packed, sha256Prefix: DataCompressor.sha256Hex(for: packed),
            flags: [.zlibCompressed, .encryptedAESGCM], protocolVersion: 2,
            originalSize: payload.count, passphrase: "pw", context: "ctx")
        let ok = await finalizer.finalizeInBackground()
        XCTAssertEqual(try ok.get(), payload)

        var bad = finalizer
        bad.passphrase = "nope"
        let failed = await bad.finalizeInBackground()
        XCTAssertEqual(failed, .failure(.decryptionFailed))

        var corrupt = finalizer
        corrupt.stream[corrupt.stream.startIndex] ^= 0xff
        let mismatch = await corrupt.finalizeInBackground()
        XCTAssertEqual(mismatch, .failure(.checksumMismatch))

        let task = Task { await finalizer.finalizeInBackground() }
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .failure(.cancelled))
    }
}
