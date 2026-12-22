import XCTest
import Compression
import Darwin
@testable import QRDropCore

final class DecompressionBombTests: XCTestCase {
    /// Streams `zeroBytes` zero bytes through a raw DEFLATE encoder without materializing the input.
    private func makeZeroBomb(zeroBytes: Int) throws -> Data {
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw XCTSkip("compression_stream_init failed")
        }
        defer { compression_stream_destroy(streamPtr) }

        let inputChunk = [UInt8](repeating: 0, count: 1 << 20)
        var outBuffer = [UInt8](repeating: 0, count: 1 << 16)
        var output = Data()
        var remaining = zeroBytes

        try inputChunk.withUnsafeBufferPointer { input in
            try outBuffer.withUnsafeMutableBufferPointer { out in
                var status = COMPRESSION_STATUS_OK
                repeat {
                    if streamPtr.pointee.src_size == 0 && remaining > 0 {
                        let take = min(remaining, input.count)
                        streamPtr.pointee.src_ptr = input.baseAddress!
                        streamPtr.pointee.src_size = take
                        remaining -= take
                    }
                    streamPtr.pointee.dst_ptr = out.baseAddress!
                    streamPtr.pointee.dst_size = out.count
                    let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    status = compression_stream_process(streamPtr, flags)
                    guard status != COMPRESSION_STATUS_ERROR else { throw XCTSkip("encode failed") }
                    output.append(out.baseAddress!, count: out.count - streamPtr.pointee.dst_size)
                } while status != COMPRESSION_STATUS_END
            }
        }
        return output
    }

    private func peakResidentBytes() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss) // bytes on Darwin
    }

    func testBoundedDecompressionDoesNotInflateBeyondLimit() throws {
        let bomb = try makeZeroBomb(zeroBytes: 256 << 20) // 256 MiB of zeros
        XCTAssertLessThan(bomb.count, 2 << 20)

        let before = peakResidentBytes()
        let result = DataCompressor.decompressBounded(
            bomb,
            isCompressed: true,
            expectedSize: 1 << 20,
            maxOutputSize: 1 << 20
        )
        let growth = peakResidentBytes() - before

        XCTAssertNil(result)
        XCTAssertLessThan(growth, 64 << 20, "decompressBounded inflated \(growth >> 20) MiB for a 1 MiB limit")
    }

    func testBoundedDecompressionRoundTripsAndRejectsSizeMismatch() throws {
        let original = Data((0..<200_000).map { UInt8(truncatingIfNeeded: ($0 * 31) % 97) })
        let (compressed, isCompressed) = DataCompressor.compressWithFlag(original)
        XCTAssertTrue(isCompressed)

        XCTAssertEqual(
            DataCompressor.decompressBounded(compressed, isCompressed: true, expectedSize: original.count),
            original
        )
        XCTAssertNil(DataCompressor.decompressBounded(compressed, isCompressed: true, expectedSize: original.count - 1))
        XCTAssertNil(DataCompressor.decompressBounded(compressed, isCompressed: true, expectedSize: original.count + 1))
        XCTAssertNil(DataCompressor.decompressBounded(compressed.prefix(compressed.count / 2), isCompressed: true, expectedSize: original.count))

        // QRF1 compatibility: an uncompressed payload whose length matches is passed through.
        let raw = Data("not deflate at all".utf8)
        XCTAssertEqual(DataCompressor.decompressBounded(raw, isCompressed: true, expectedSize: raw.count), raw)
    }
}
