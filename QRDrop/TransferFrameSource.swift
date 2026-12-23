import Foundation

/// The endless sequence of frames a sender shows for one file, made one at a time.
///
/// Up to 2,048 blocks (about 1.3 MB) the frames are fountain coded (`QRFF`, readable since v0.2): a lost
/// frame is replaced by any later one. Larger files use numbered `QRF2` chunks in repeated passes.
/// Every pass has another order, so a camera that misses frames at a regular interval does not miss
/// the same chunks each time.
public nonisolated struct TransferFrameSource: Sendable {
    private enum Kind: Sendable {
        case fountain(FountainEncoder)
        case chunked([TransferPacket])
    }

    private let kind: Kind
    public let fileID: String
    public let fileName: String
    public let originalSize: Int
    public let isEncrypted: Bool
    /// Frames a receiver needs if none is lost.
    public let minimumFrameCount: Int

    public static func randomFileID() -> String {
        String(UUID().uuidString.prefix(8)).lowercased()
    }

    /// Runs compression and, with a passphrase, the slow key derivation: call it off the main actor.
    public init(fileName: String, data: Data, passphrase: String? = nil, fileID: String = Self.randomFileID()) throws {
        self.fileID = fileID
        self.fileName = TransferPacket.sanitizeFileName(fileName)
        originalSize = data.count
        isEncrypted = passphrase != nil
        // Bigger frames for bigger files: fewer frames, but each code is finer and harder to read.
        let size = data.count > 100_000 ? 650 : 450
        if TransferPacket.maxStreamLength(forOriginalSize: data.count) <= size * FountainDroplet.maxSourceBlocks {
            let encoder = try FountainEncoder(
                fileName: fileName, rawFileData: data, fileID: fileID, blockSize: size, passphrase: passphrase)
            kind = .fountain(encoder)
            minimumFrameCount = encoder.sourceBlocks
        } else {
            let packets = try TransferSessionAssembler.encodePackets(
                fileName: fileName, data: data, fileID: fileID, chunkSize: size, passphrase: passphrase)
            kind = .chunked(packets)
            minimumFrameCount = packets.count
        }
    }

    public var isFountainCoded: Bool {
        if case .fountain = kind { return true }
        return false
    }

    /// Text of the frame at `position`, counted from 0 without end.
    public func frame(at position: Int) -> String {
        switch kind {
        case .fountain(let encoder):
            return encoder.makeDroplet(seed: Self.seed(at: max(0, position), blocks: encoder.sourceBlocks)).serialize()
        case .chunked(let packets):
            return packets[Self.chunkIndex(at: max(0, position), count: packets.count)].serializeV2()
        }
    }

    /// Every block once, then combined droplets. Any seed is valid, but the sparse ones (85 %) mostly repeat
    /// what is known near the end, so three of four frames use a seed that combines half of all blocks.
    /// The fourth stays as it comes: droplets of one even degree alone could never solve the last block.
    static func seed(at position: Int, blocks: Int) -> UInt32 {
        guard position >= blocks else { return UInt32(position) }
        if blocks < 5 {
            // Hardly anything to combine: repeat the blocks, in no fixed order.
            var rng = SplitMix64(seed: UInt64(position))
            return UInt32(rng.nextInt(upperBound: blocks))
        }
        let group = position - blocks
        let first = blocks + group * 64
        if blocks >= 16, group % 4 != 3 {
            for seed in first..<(first + 64)
            where FountainEncoder.isDense(seed: UInt32(truncatingIfNeeded: seed), sourceBlocks: blocks) {
                return UInt32(truncatingIfNeeded: seed)
            }
        }
        return UInt32(truncatingIfNeeded: first)
    }

    /// First pass in order; later passes step through the chunks with a stride that visits each one once.
    static func chunkIndex(at position: Int, count: Int) -> Int {
        let (pass, offset) = position.quotientAndRemainder(dividingBy: count)
        guard pass > 0, count > 2 else { return offset }
        var rng = SplitMix64(seed: UInt64(pass))
        var stride = 1 + rng.nextInt(upperBound: count - 1)
        while gcd(stride, count) != 1 { stride = stride % (count - 1) + 1 }
        return (offset * stride + rng.nextInt(upperBound: count)) % count
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        b == 0 ? a : gcd(b, a % b)
    }
}
