import Foundation
import CryptoKit
import Compression

/// Version metadata for QRDrop library, app, and CLI.
public nonisolated enum QRDropVersion {
    public static let current = "0.5.0"
}

/// IEEE 802.3 CRC-32 checksum calculator for per-frame QR packet integrity verification.
public nonisolated enum CRC32 {
    private static let table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    public static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ table[idx]
        }
        return crc ^ 0xFFFFFFFF
    }

    public static func hex(_ data: Data) -> String {
        String(format: "%08x", checksum(data))
    }

    public static func verify(_ data: Data, expectedHex: String) -> Bool {
        let normalized = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.count == 8, normalized.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        return hex(data) == normalized
    }
}

/// Bitflags describing transformations applied to a transfer stream.
public nonisolated struct PacketFlags: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let none: PacketFlags = []
    public static let zlibCompressed = PacketFlags(rawValue: 1 << 0)
    public static let encryptedAESGCM = PacketFlags(rawValue: 1 << 1)
    public static let fountainCoded = PacketFlags(rawValue: 1 << 2)
}

/// 오프라인 QR 파일 전송 프로토콜 패킷
/// QRF1 포맷: QRF1|fileID|chunkIndex|totalChunks|fileNameBase64|originalSize|sha256Prefix|payloadBase64
/// QRF2 포맷: QRF2|fileID|chunkIndex|totalChunks|flags|fileNameBase64|originalSize|sha256Hex|chunkCRC32Hex|payloadBase64
public nonisolated struct TransferPacket: Sendable, Equatable {
    public static let magicHeader = "QRF1"
    public static let magicHeaderV2 = "QRF2"

    public static let defaultMaxTotalChunks = 65_536
    public static let defaultMaxOriginalSize = 100 * 1024 * 1024
    public static let defaultMaxChunkBytes = 16_384

    public let protocolVersion: Int
    public let fileID: String
    public let chunkIndex: Int
    public let totalChunks: Int
    public let flags: PacketFlags
    public let fileName: String
    public let originalSize: Int
    public let sha256Prefix: String
    public let chunkCRC32: String
    public let payloadData: Data

    public init(
        fileID: String,
        chunkIndex: Int,
        totalChunks: Int,
        fileName: String,
        originalSize: Int,
        sha256Prefix: String,
        payloadData: Data,
        protocolVersion: Int = 1,
        flags: PacketFlags = [.zlibCompressed],
        chunkCRC32: String? = nil
    ) {
        self.protocolVersion = protocolVersion == 2 ? 2 : 1
        self.fileID = fileID
        self.chunkIndex = chunkIndex
        self.totalChunks = totalChunks
        self.flags = flags
        self.fileName = Self.sanitizeFileName(fileName)
        self.originalSize = originalSize
        self.sha256Prefix = sha256Prefix.lowercased()
        self.chunkCRC32 = (chunkCRC32 ?? CRC32.hex(payloadData)).lowercased()
        self.payloadData = payloadData
    }

    /// Sanitizes an untrusted filename against path traversal, null bytes, and control characters.
    public static func sanitizeFileName(_ raw: String) -> String {
        let normalizedSeparators = raw.replacingOccurrences(of: "\\", with: "/")
        let components = normalizedSeparators.split(separator: "/").map(String.init)
        let candidate = components.last(where: { !$0.isEmpty && $0 != "." && $0 != ".." }) ?? ""

        // Control characters, and the invisible marks that can make "fdp.exe" read as "exe.pdf".
        let filteredScalars = candidate.unicodeScalars.filter { scalar in
            scalar.properties.generalCategory != .control
                && !scalar.properties.isBidiControl
                && !["\u{200B}", "\u{2028}", "\u{2029}", "\u{FEFF}"].contains(scalar)
        }
        var cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.isEmpty {
            return "transfer.bin"
        }
        return shortened(cleaned)
    }

    /// Longest file name, in UTF-8 bytes, that common file systems accept.
    public static let maxFileNameBytes = 255

    /// Cuts a name to `maxFileNameBytes` at a character boundary and keeps a normal extension.
    private static func shortened(_ name: String) -> String {
        guard name.utf8.count > maxFileNameBytes else { return name }
        var stem = Substring(name)
        var suffix = ""
        if let dot = name.lastIndex(of: "."), name[dot...].utf8.count <= 32 {
            stem = name[..<dot]
            suffix = String(name[dot...])
        }
        var kept = ""
        var bytes = suffix.utf8.count
        for character in stem {
            bytes += character.utf8.count
            guard bytes <= maxFileNameBytes else { break }
            kept.append(character)
        }
        kept = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? "transfer" + (suffix.isEmpty ? ".bin" : suffix) : kept + suffix
    }

    /// Longest stream an honest sender produces: the data is only compressed when that makes it smaller,
    /// and an encryption envelope adds at most 53 bytes.
    public static func maxStreamLength(forOriginalSize size: Int) -> Int {
        size + 64
    }

    /// Validates a session/file identifier string.
    public static func isValidFileID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
        }
    }

    /// 직렬화하여 QR 코드에 담길 문자열 생성 (기본: protocolVersion에 따라 QRF1 또는 QRF2)
    public func serialize() -> String {
        if protocolVersion == 2 {
            return serializeV2()
        }
        let fileNameBase64 = Data(fileName.utf8).base64EncodedString()
        let payloadBase64 = payloadData.base64EncodedString()
        return [
            Self.magicHeader,
            fileID,
            String(chunkIndex),
            String(totalChunks),
            fileNameBase64,
            String(originalSize),
            sha256Prefix,
            payloadBase64
        ].joined(separator: "|")
    }

    /// QRF2 포맷으로 직렬화 (CRC32 및 플래그 포함)
    public func serializeV2() -> String {
        let fileNameBase64 = Data(fileName.utf8).base64EncodedString()
        let payloadBase64 = payloadData.base64EncodedString()
        return [
            Self.magicHeaderV2,
            fileID,
            String(chunkIndex),
            String(totalChunks),
            String(flags.rawValue),
            fileNameBase64,
            String(originalSize),
            sha256Prefix,
            chunkCRC32,
            payloadBase64
        ].joined(separator: "|")
    }

    /// QR 코드 텍스트로부터 패킷 역직렬화 (QRF1 및 QRF2 모두 지원, 악의적 입력 검증 포함)
    public static func deserialize(
        from text: String,
        maxTotalChunks: Int = defaultMaxTotalChunks,
        maxOriginalSize: Int = defaultMaxOriginalSize,
        maxChunkBytes: Int = defaultMaxChunkBytes
    ) -> TransferPacket? {
        let parts = text.components(separatedBy: "|")
        guard let header = parts.first else { return nil }

        if header == magicHeader {
            guard parts.count == 8 else { return nil }
            let fileID = parts[1]
            guard isValidFileID(fileID),
                  let chunkIndex = Int(parts[2]),
                  let totalChunks = Int(parts[3]),
                  totalChunks >= 1,
                  totalChunks <= maxTotalChunks,
                  chunkIndex >= 0,
                  chunkIndex < totalChunks,
                  let fileNameData = Data(base64Encoded: parts[4]),
                  fileNameData.count <= 1024,
                  let rawFileName = String(data: fileNameData, encoding: .utf8),
                  !rawFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let originalSize = Int(parts[5]),
                  originalSize >= 0,
                  originalSize <= maxOriginalSize,
                  let payloadData = Data(base64Encoded: parts[7]),
                  payloadData.count <= maxChunkBytes else {
                return nil
            }

            // Every chunk carries at least one byte, so more chunks than bytes can never complete.
            if (originalSize > 0 && payloadData.isEmpty) || totalChunks > maxStreamLength(forOriginalSize: originalSize) {
                return nil
            }

            let sha256Prefix = parts[6].lowercased()
            guard (sha256Prefix.count >= 8 && sha256Prefix.count <= 64),
                  sha256Prefix.allSatisfy({ $0.isHexDigit }) else {
                return nil
            }

            return TransferPacket(
                fileID: fileID,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                fileName: sanitizeFileName(rawFileName),
                originalSize: originalSize,
                sha256Prefix: sha256Prefix,
                payloadData: payloadData,
                protocolVersion: 1,
                flags: [.zlibCompressed]
            )
        } else if header == magicHeaderV2 {
            guard parts.count == 10 else { return nil }
            let fileID = parts[1]
            guard isValidFileID(fileID),
                  let chunkIndex = Int(parts[2]),
                  let totalChunks = Int(parts[3]),
                  totalChunks >= 1,
                  totalChunks <= maxTotalChunks,
                  chunkIndex >= 0,
                  chunkIndex < totalChunks,
                  let flagsRaw = UInt8(parts[4]),
                  let fileNameData = Data(base64Encoded: parts[5]),
                  fileNameData.count <= 1024,
                  let rawFileName = String(data: fileNameData, encoding: .utf8),
                  !rawFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let originalSize = Int(parts[6]),
                  originalSize >= 0,
                  originalSize <= maxOriginalSize,
                  let payloadData = Data(base64Encoded: parts[9]),
                  payloadData.count <= maxChunkBytes else {
                return nil
            }

            // Every chunk carries at least one byte, so more chunks than bytes can never complete.
            if (originalSize > 0 && payloadData.isEmpty) || totalChunks > maxStreamLength(forOriginalSize: originalSize) {
                return nil
            }

            let sha256Hex = parts[7].lowercased()
            guard (sha256Hex.count >= 8 && sha256Hex.count <= 64),
                  sha256Hex.allSatisfy({ $0.isHexDigit }) else {
                return nil
            }

            let crcHex = parts[8].lowercased()
            guard CRC32.verify(payloadData, expectedHex: crcHex) else {
                return nil
            }

            return TransferPacket(
                fileID: fileID,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                fileName: sanitizeFileName(rawFileName),
                originalSize: originalSize,
                sha256Prefix: sha256Hex,
                payloadData: payloadData,
                protocolVersion: 2,
                flags: PacketFlags(rawValue: flagsRaw),
                chunkCRC32: crcHex
            )
        }

        return nil
    }
}

/// 데이터 압축 및 해시 무결성 유틸리티
public nonisolated enum DataCompressor {
    /// 데이터를 zlib 압축 (실패하거나 압축 이득이 없으면 원본 반환)
    public static func compress(_ data: Data) -> Data {
        compressWithFlag(data).data
    }

    /// 데이터를 zlib 압축하고 실제로 압축이 적용되었는지 여부를 함께 반환
    public static func compressWithFlag(_ data: Data) -> (data: Data, isCompressed: Bool) {
        guard !data.isEmpty else { return (data, false) }
        do {
            let compressed = try (data as NSData).compressed(using: .zlib) as Data
            if compressed.count < data.count {
                return (compressed, true)
            }
            return (data, false)
        } catch {
            return (data, false)
        }
    }

    /// zlib 압축 해제 (기존 호환용 API: 압축되지 않은 데이터인 경우 원본 반환)
    public static func decompress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        do {
            return try (data as NSData).decompressed(using: .zlib) as Data
        } catch {
            return data
        }
    }

    /// 크기 상한 및 예상 원본 크기를 검증하는 안전한 압축 해제
    public static func decompressBounded(
        _ data: Data,
        isCompressed: Bool,
        expectedSize: Int,
        maxOutputSize: Int = TransferPacket.defaultMaxOriginalSize
    ) -> Data? {
        guard expectedSize >= 0, expectedSize <= maxOutputSize else {
            return nil
        }
        if !isCompressed {
            guard data.count == expectedSize else { return nil }
            return data
        }
        // QRF1 has no "compressed" flag. Every sender since v0.1 compresses only when the result is
        // strictly smaller, so a stream as long as the file is the file itself. Inflating it anyway
        // returned wrong bytes for files that happen to be valid DEFLATE.
        if data.count == expectedSize {
            return data
        }
        if expectedSize == 0 {
            return nil
        }
        switch inflateRawDeflate(data, outputLimit: expectedSize) {
        case .success(let decompressed):
            return decompressed.count == expectedSize ? decompressed : nil
        case .exceedsLimit, .invalidStream:
            // Output stops at the declared size instead of inflating a decompression bomb into memory.
            return nil
        }
    }

    private enum InflateOutcome {
        case success(Data)
        case exceedsLimit
        case invalidStream
    }

    /// Streams raw DEFLATE (the format `NSData.compressed(using: .zlib)` writes) and stops once
    /// the output would exceed `outputLimit` bytes, so memory stays bounded by the limit.
    private static func inflateRawDeflate(_ data: Data, outputLimit: Int) -> InflateOutcome {
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return .invalidStream
        }
        defer { compression_stream_destroy(streamPtr) }

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        var output = Data()
        output.reserveCapacity(min(outputLimit, 16 * 1024 * 1024))

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> InflateOutcome in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return .invalidStream }
            streamPtr.pointee.src_ptr = base
            streamPtr.pointee.src_size = raw.count
            while true {
                let inputBefore = streamPtr.pointee.src_size
                streamPtr.pointee.dst_ptr = buffer
                streamPtr.pointee.dst_size = bufferSize
                let status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - streamPtr.pointee.dst_size
                if produced > 0 {
                    guard output.count + produced <= outputLimit else { return .exceedsLimit }
                    output.append(buffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_END:
                    return .success(output)
                case COMPRESSION_STATUS_OK:
                    // No progress (for example, all input consumed by a truncated stream).
                    if produced == 0 && streamPtr.pointee.src_size == inputBefore { return .invalidStream }
                default:
                    return .invalidStream
                }
            }
        }
    }

    /// SHA-256 체크섬 계산 (앞 8자리 hex 반환)
    public static func sha256Prefix(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// 전체 64자리 SHA-256 해시 hex 반환
    public static func sha256Hex(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 8자리 prefix 또는 전체 64자리 SHA-256 해시 일치 여부 검증
    public static func verifySHA256(_ data: Data, expectedHexOrPrefix: String) -> Bool {
        let normalized = expectedHexOrPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.count >= 8, normalized.count <= 64, normalized.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        let fullHex = sha256Hex(for: data)
        return fullHex.hasPrefix(normalized)
    }
}

/// 전송 파일 메타데이터
public nonisolated struct TransferredFileInfo: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let size: Int
    public let data: Data
    public let transferDuration: TimeInterval

    public init(id: String, name: String, size: Int, data: Data, transferDuration: TimeInterval) {
        self.id = id
        self.name = name
        self.size = size
        self.data = data
        self.transferDuration = transferDuration
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// The beginning of a UTF-8 text file, or `nil` for other data. A view never lays out megabytes of text.
    public func textPreview(maxBytes: Int = 4_096) -> String? {
        guard !data.isEmpty else { return nil }
        if data.count <= maxBytes { return String(data: data, encoding: .utf8) }
        // The cut may split one character: up to three bytes of it may be left over.
        for extra in 0..<4 {
            if let text = String(data: data.prefix(maxBytes - extra), encoding: .utf8) { return text + "\n…" }
        }
        return nil
    }
}

/// Reassembly errors emitted by `TransferSessionAssembler`.
public nonisolated enum TransferReassemblyError: Error, Equatable, Sendable {
    case invalidFrame
    case metadataMismatch
    case missingChunk(Int)
    case checksumMismatch
    case decryptionRequired
    case decryptionFailed
    case decompressionFailed
}

/// Reasons a sender refuses to start, instead of showing frames no receiver can use.
public nonisolated enum TransferEncodingError: Error, Equatable, Sendable, CustomStringConvertible {
    case fileTooLarge(limit: Int)
    case tooManyFrames(limit: Int)
    case invalidFileID
    case emptyPassphrase
    /// QRF1 frames have no field that says "encrypted", so no receiver could open them.
    case version1CannotEncrypt

    public var description: String {
        switch self {
        case .fileTooLarge(let limit): return "the file is larger than the \(limit / 1_048_576) MiB a receiver accepts"
        case .tooManyFrames(let limit): return "this chunk size needs more than \(limit) frames; use a larger one"
        case .invalidFileID: return "the file ID must be 1 to 64 letters, digits, '-' or '_'"
        case .emptyPassphrase: return "the passphrase is empty; nothing would be encrypted"
        case .version1CannotEncrypt: return "QRF1 frames cannot be encrypted; leave out --v1 or the passphrase"
        }
    }

    /// Checks shared by every encoder.
    static func check(dataCount: Int, fileID: String, passphrase: String?) throws {
        guard dataCount <= TransferPacket.defaultMaxOriginalSize else {
            throw TransferEncodingError.fileTooLarge(limit: TransferPacket.defaultMaxOriginalSize)
        }
        guard TransferPacket.isValidFileID(fileID) else { throw TransferEncodingError.invalidFileID }
        guard passphrase?.isEmpty != true else { throw TransferEncodingError.emptyPassphrase }
    }
}

/// Result of feeding a scanned QR frame into `TransferSessionAssembler`.
public nonisolated enum FrameIngestResult: Sendable, Equatable {
    case duplicate
    case accepted(received: Int, total: Int)
    case completed(TransferredFileInfo)
}

/// Standalone out-of-order reassembly engine supporting QRF1, QRF2, and QRFF fountain frames.
/// Frames of several transfers may arrive mixed; each is collected separately.
public nonisolated struct TransferSessionAssembler: Sendable {
    private var store = TransferSessionStore()

    public init() {}

    public mutating func reset() {
        store.removeAll()
    }

    public var activeFileID: String? { store.active?.identity.fileID }
    public var fileName: String { store.active?.fileName ?? "" }
    public var originalSize: Int { store.active?.identity.originalSize ?? 0 }
    public var expectedSHA256: String { store.active?.identity.sha256 ?? "" }
    public var totalChunks: Int { store.active?.identity.totalChunks ?? 0 }
    public var flags: PacketFlags { store.active?.flags ?? [.zlibCompressed] }
    public var protocolVersion: Int { store.active?.identity.protocolVersion ?? 1 }
    public var receivedChunks: [Int: Data] { store.active?.chunks ?? [:] }
    public var fountainDecoder: FountainDecoder? { store.active?.decoder }
    public var receivedCount: Int { store.active?.receivedCount ?? 0 }

    public var progress: Double {
        guard totalChunks > 0 else { return 0 }
        return min(1.0, Double(receivedCount) / Double(totalChunks))
    }

    public var missingIndices: [Int] {
        guard let session = store.active, session.decoder == nil else { return [] }
        return (0..<session.identity.totalChunks).filter { session.chunks[$0] == nil }
    }

    /// Builds a sequence of QRF1 or QRF2 packets from raw file data.
    public static func encodePackets(
        fileName: String,
        data: Data,
        fileID: String = String(UUID().uuidString.prefix(6)).lowercased(),
        chunkSize: Int = 450,
        protocolVersion: Int = 2,
        passphrase: String? = nil
    ) throws -> [TransferPacket] {
        try TransferEncodingError.check(dataCount: data.count, fileID: fileID, passphrase: passphrase)
        guard protocolVersion == 2 || passphrase == nil else { throw TransferEncodingError.version1CannotEncrypt }
        let effectiveChunkSize = max(16, min(chunkSize, TransferPacket.defaultMaxChunkBytes))
        let (compressedPayload, isCompressed) = DataCompressor.compressWithFlag(data)
        var flags: PacketFlags = isCompressed ? [.zlibCompressed] : []

        let framedData: Data
        if let passphrase, !passphrase.isEmpty {
            framedData = try EncryptedPayloadEnvelope.packBinary(
                plaintext: compressedPayload,
                passphrase: passphrase,
                context: fileID
            )
            flags.insert(.encryptedAESGCM)
        } else {
            framedData = compressedPayload
        }

        let sha = protocolVersion == 2
            ? DataCompressor.sha256Hex(for: framedData)
            : DataCompressor.sha256Prefix(for: framedData)

        let totalChunks = max(1, Int(ceil(Double(max(1, framedData.count)) / Double(effectiveChunkSize))))
        guard totalChunks <= TransferPacket.defaultMaxTotalChunks else {
            throw TransferEncodingError.tooManyFrames(limit: TransferPacket.defaultMaxTotalChunks)
        }
        var packets: [TransferPacket] = []
        packets.reserveCapacity(totalChunks)

        for index in 0..<totalChunks {
            let start = index * effectiveChunkSize
            let end = min(start + effectiveChunkSize, framedData.count)
            let chunk = start < end ? framedData.subdata(in: start..<end) : Data()
            packets.append(
                TransferPacket(
                    fileID: fileID,
                    chunkIndex: index,
                    totalChunks: totalChunks,
                    fileName: fileName,
                    originalSize: data.count,
                    sha256Prefix: sha,
                    payloadData: chunk,
                    protocolVersion: protocolVersion,
                    flags: flags
                )
            )
        }

        return packets
    }

    /// Feeds a serialized QRF1, QRF2, or QRFF frame and returns progress or the reconstructed file.
    public mutating func ingest(
        frameText: String,
        passphrase: String? = nil,
        elapsedDuration: TimeInterval = 0.1
    ) throws -> FrameIngestResult {
        guard let frame = TransferFrame(frameText) else {
            throw TransferReassemblyError.invalidFrame
        }
        return try ingest(frame, passphrase: passphrase, elapsedDuration: elapsedDuration)
    }

    public mutating func ingestPacket(
        _ packet: TransferPacket,
        passphrase: String? = nil,
        elapsedDuration: TimeInterval = 0.1
    ) throws -> FrameIngestResult {
        try ingest(.packet(packet), passphrase: passphrase, elapsedDuration: elapsedDuration)
    }

    public mutating func ingestFountainDroplet(
        _ droplet: FountainDroplet,
        passphrase: String? = nil,
        elapsedDuration: TimeInterval = 0.1
    ) throws -> FrameIngestResult {
        try ingest(.droplet(droplet), passphrase: passphrase, elapsedDuration: elapsedDuration)
    }

    private mutating func ingest(
        _ frame: TransferFrame,
        passphrase: String?,
        elapsedDuration: TimeInterval
    ) throws -> FrameIngestResult {
        store.activate(for: frame)
        guard let added = store.active?.add(frame), added != .conflict else {
            throw TransferReassemblyError.metadataMismatch
        }
        guard let session = store.active, !session.isFinished else { return .duplicate }
        guard let stream = session.stream() else {
            return added == .duplicate
                ? .duplicate
                : .accepted(received: session.receivedCount, total: session.identity.totalChunks)
        }

        let result = ReceivedStreamFinalizer(
            stream: stream,
            sha256Prefix: session.identity.sha256,
            flags: session.flags,
            protocolVersion: session.identity.protocolVersion,
            originalSize: session.identity.originalSize,
            passphrase: passphrase ?? "",
            context: session.identity.fileID
        ).finalize()
        switch result {
        case .success(let data):
            store.active?.isFinished = true
            return .completed(TransferredFileInfo(
                id: session.identity.fileID,
                name: session.fileName,
                size: data.count,
                data: data,
                transferDuration: max(0.001, elapsedDuration)
            ))
        case .failure(.checksumMismatch):
            store.active?.discardCollected()
            throw TransferReassemblyError.checksumMismatch
        case .failure(.passphraseRequired):
            throw TransferReassemblyError.decryptionRequired
        case .failure(.decryptionFailed), .failure(.cancelled):
            throw TransferReassemblyError.decryptionFailed
        case .failure(.decompressionFailed):
            store.active?.discardCollected()
            throw TransferReassemblyError.decompressionFailed
        }
    }
}
