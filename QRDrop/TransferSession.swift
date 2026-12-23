import Foundation

/// Everything that must agree between two frames before their data may be combined.
/// The file ID alone is six characters chosen by the sender, so it is not enough.
public nonisolated struct TransferIdentity: Hashable, Sendable {
    public let fileID: String
    public let sha256: String
    public let originalSize: Int
    public let totalChunks: Int
    public let flags: UInt8
    public let protocolVersion: Int
    /// Block size and stream length of a fountain transfer, 0 otherwise.
    public let blockSize: Int
    public let streamLength: Int

    public init(_ packet: TransferPacket) {
        fileID = packet.fileID
        sha256 = packet.sha256Prefix
        originalSize = packet.originalSize
        totalChunks = packet.totalChunks
        flags = packet.flags.rawValue
        protocolVersion = packet.protocolVersion
        blockSize = 0
        streamLength = 0
    }

    public init(_ droplet: FountainDroplet) {
        fileID = droplet.fileID
        sha256 = droplet.sha256Hex
        originalSize = droplet.originalSize
        totalChunks = droplet.sourceBlocks
        flags = droplet.flags.rawValue
        protocolVersion = 2
        blockSize = droplet.blockSize
        streamLength = droplet.streamLength
    }
}

/// A parsed frame of any supported format.
public nonisolated enum TransferFrame: Sendable {
    case packet(TransferPacket)
    case droplet(FountainDroplet)

    /// Parses `QRF1`, `QRF2` or `QRFF`; `nil` for anything else or a damaged frame.
    public init?(_ text: String) {
        if text.hasPrefix(FountainDroplet.magicHeader + "|") {
            guard let droplet = FountainDroplet.deserialize(from: text) else { return nil }
            self = .droplet(droplet)
        } else {
            guard let packet = TransferPacket.deserialize(from: text) else { return nil }
            self = .packet(packet)
        }
    }

    /// True if `text` claims to be a transfer frame, valid or not.
    public static func hasFrameHeader(_ text: String) -> Bool {
        [TransferPacket.magicHeader, TransferPacket.magicHeaderV2, FountainDroplet.magicHeader]
            .contains { text.hasPrefix($0 + "|") }
    }

    public var identity: TransferIdentity {
        switch self {
        case .packet(let packet): return TransferIdentity(packet)
        case .droplet(let droplet): return TransferIdentity(droplet)
        }
    }
}

/// Collected frames of one transfer.
public nonisolated struct TransferSession: Sendable {
    public enum AddResult: Sendable, Equatable {
        case progress
        case duplicate
        /// Another payload for a chunk that is already there, or a droplet that does not belong here.
        case conflict
    }

    public let identity: TransferIdentity
    public let fileName: String
    public let flags: PacketFlags
    public let startedAt: Date
    public private(set) var chunks: [Int: Data] = [:]
    public private(set) var decoder: FountainDecoder?
    private var collectedBytes = 0
    /// Set once the file was handed over, so later frames do not finish it again.
    public var isFinished = false
    /// Set when another transfer interrupted the final decryption; it is not interrupted twice.
    public var wasInterrupted = false

    public init(for frame: TransferFrame, startedAt: Date = Date()) {
        identity = frame.identity
        self.startedAt = startedAt
        switch frame {
        case .packet(let packet):
            fileName = packet.fileName
            flags = packet.flags
        case .droplet(let droplet):
            fileName = droplet.fileName
            flags = droplet.flags
            decoder = FountainDecoder(for: droplet)
        }
    }

    public var receivedCount: Int { decoder?.rank ?? chunks.count }
    public var isComplete: Bool { receivedCount == identity.totalChunks }

    public mutating func add(_ frame: TransferFrame) -> AddResult {
        guard frame.identity == identity else { return .conflict }
        switch frame {
        case .droplet(let droplet):
            let before = receivedCount
            guard decoder?.ingest(droplet) == true else { return .conflict }
            return receivedCount > before ? .progress : .duplicate
        case .packet(let packet):
            if let existing = chunks[packet.chunkIndex] {
                return existing == packet.payloadData ? .duplicate : .conflict
            }
            // No honest stream is longer than the file plus the encryption header, so memory stays bounded.
            guard collectedBytes + packet.payloadData.count
                    <= TransferPacket.maxStreamLength(forOriginalSize: identity.originalSize) else {
                return .conflict
            }
            collectedBytes += packet.payloadData.count
            chunks[packet.chunkIndex] = packet.payloadData
            return .progress
        }
    }

    /// The transferred stream (still compressed and possibly encrypted) once every part is in.
    public func stream() -> Data? {
        if let decoder { return decoder.reconstructedStream() }
        guard isComplete else { return nil }
        var merged = Data()
        merged.reserveCapacity(collectedBytes)
        for index in 0..<identity.totalChunks {
            guard let chunk = chunks[index] else { return nil }
            merged.append(chunk)
        }
        return merged
    }

    /// Drops everything collected. A failed checksum does not say which frame was wrong, so all are read again.
    public mutating func discardCollected() {
        chunks.removeAll()
        collectedBytes = 0
        decoder = decoder?.emptied()
    }
}

/// The transfer being shown plus a few others seen in between, so that frames of a second transfer
/// neither mix with the first one nor throw its progress away.
public nonisolated struct TransferSessionStore: Sendable {
    public static let maximumParked = 16

    public var active: TransferSession?
    private var parked: [TransferSession] = []

    public init() {}

    /// Makes the transfer `frame` belongs to the active one. Returns true if it is seen for the first time.
    @discardableResult
    public mutating func activate(for frame: TransferFrame) -> Bool {
        let identity = frame.identity
        if active?.identity == identity { return false }
        if let current = active { park(current) }
        if let index = parked.firstIndex(where: { $0.identity == identity }) {
            active = parked.remove(at: index)
            return false
        }
        active = TransferSession(for: frame)
        trim()
        return true
    }

    /// Stores a frame of another transfer without switching to it.
    public mutating func addInBackground(_ frame: TransferFrame) {
        let identity = frame.identity
        if let index = parked.firstIndex(where: { $0.identity == identity }) {
            _ = parked[index].add(frame)
            return
        }
        var session = TransferSession(for: frame)
        _ = session.add(frame)
        parked.append(session)
        trim()
    }

    public mutating func removeAll() {
        active = nil
        parked.removeAll()
    }

    private mutating func park(_ session: TransferSession) {
        parked.append(session)
        active = nil
    }

    /// Drops the session with the least progress, among equals the one seen longest ago: a flood of invented transfers cannot push out a real one.
    private mutating func trim() {
        while parked.count > Self.maximumParked {
            let index = parked.indices.min { rank(parked[$0]) < rank(parked[$1]) }!
            parked.remove(at: index)
        }
    }

    private func rank(_ session: TransferSession) -> Int {
        session.isFinished ? 0 : session.receivedCount
    }
}
