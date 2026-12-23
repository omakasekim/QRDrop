import XCTest
import CoreImage
import Vision
@testable import QRDropCore

/// The whole path without a screen or camera: file, frames, QR images, Vision, reassembly.
final class OpticalLoopTests: XCTestCase {
    private func randomData(_ count: Int, seed: UInt64 = 3) -> Data {
        var rng = SplitMix64(seed: seed)
        return Data((0..<count).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
    }

    private func read(_ image: CGImage) throws -> String? {
        let code = CIImage(cgImage: image)
        let area = code.extent.insetBy(dx: -32, dy: -32)
        let photo = try XCTUnwrap(CIContext().createCGImage(
            code.composited(over: CIImage(color: .white).cropped(to: area)), from: area))
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: photo).perform([request])
        return request.results?.first?.payloadStringValue
    }

    @MainActor
    func testEncryptedFileSurvivesDrawingReadingAndLoss() async throws {
        let data = randomData(9_000)
        let source = try TransferFrameSource(
            fileName: "여행 사진 " + String(repeating: "가", count: 100) + ".heic", data: data, passphrase: "바른 말")
        let vm = ReceiverViewModel()
        vm.decryptionPassphrase = "바른 말"
        for position in 5..<200 where position % 4 != 0 {
            let image = try XCTUnwrap(QRGenerator.makeFrame(from: source.frame(at: position)))
            let text = try XCTUnwrap(try read(image))
            XCTAssertEqual(text, source.frame(at: position))
            vm.processScannedCode(text)
            if vm.isDecrypting { break }
        }
        await vm.waitForPendingWork()
        XCTAssertEqual(vm.completedFile?.data, data)
        XCTAssertEqual(vm.completedFile?.name.hasSuffix(".heic"), true)
    }

    /// Frames a camera must read, relative to the minimum, over random loss and any starting point.
    func testFountainOverheadStaysSmall() throws {
        var rng = SplitMix64(seed: 99)
        for size in [1, 460, 900, 1_400, 3_000, 9_000, 45_000, 95_000, 400_000, 1_330_000] {
            let data = randomData(size)
            let source = try TransferFrameSource(fileName: "a.bin", data: data, fileID: "over")
            XCTAssertTrue(source.isFountainCoded)
            let minimum = source.minimumFrameCount
            let runs = size > 300_000 ? 1 : 6
            for start in size > 1_000_000 ? [0] : [0, minimum / 2, minimum, 10 * minimum + 7] {
                var total = 0
                for _ in 0..<runs {
                    var assembler = TransferSessionAssembler()
                    var position = start, received: Data?
                    while received == nil, position < start + minimum * 4 + 400 {
                        defer { position += 1 }
                        if rng.next() % 100 < 25 { continue }
                        total += 1
                        if case .completed(let file) = try assembler.ingest(frameText: source.frame(at: position)) {
                            received = file.data
                        }
                    }
                    XCTAssertEqual(received, data, "\(size) from \(start)")
                }
                let average = Double(total) / Double(runs)
                print("QRDROP_OVERHEAD bytes=\(size) minimum=\(minimum) start=\(start) read=\(average)")
                XCTAssertLessThan(average, Double(minimum) * 1.1 + 12, "\(size) from \(start)")
            }
        }
    }

    func testLargeFileUsesNumberedChunksAndEveryPassIsComplete() throws {
        for count in [1, 2, 3, 4, 97, 2_100, 4_096] {
            for pass in 0..<4 {
                let indices = (0..<count).map { TransferFrameSource.chunkIndex(at: pass * count + $0, count: count) }
                XCTAssertEqual(Set(indices), Set(0..<count))
            }
        }
        let data = randomData(1_500_000)
        let source = try TransferFrameSource(fileName: "a.bin", data: data, fileID: "large")
        XCTAssertFalse(source.isFountainCoded)
        // A camera that misses every third frame would miss the same chunks in every pass of a fixed order.
        var assembler = TransferSessionAssembler()
        var received: Data?
        for position in 0..<(source.minimumFrameCount * 30) where position % 3 != 0 {
            if case .completed(let file) = try assembler.ingest(frameText: source.frame(at: position)) {
                received = file.data
                break
            }
        }
        XCTAssertEqual(received, data)
    }

    /// Every frame used to be drawn in advance, about 1 MB each: 5 MB of file took 8 GB.
    @MainActor
    func testLargeFileDoesNotDrawAllFramesInAdvance() async throws {
        func residentBytes() -> Int {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return usage.ru_maxrss
        }
        let data = randomData(5_000_000)
        let before = residentBytes()
        let vm = SenderViewModel()
        vm.fps = 60
        vm.prepareFile(name: "big.bin", data: data)
        await vm.waitForPreparation()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(vm.isPlaying)
        XCTAssertGreaterThan(vm.framePosition, 5)
        vm.cancelFile()
        XCTAssertLessThan(residentBytes() - before, 200 << 20)
    }
}
