import Foundation
import SwiftUI
import CryptoKit
#if canImport(AudioToolbox)
import AudioToolbox
#endif

/// Checksum, decryption and decompression of a completed transfer stream.
///
/// PBKDF2 for a QRE2 envelope takes about 0.2 s, so the receiver runs this off
/// the main actor (`finalizeInBackground`) and publishes the result back.
public nonisolated struct ReceivedStreamFinalizer: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case checksumMismatch
        case passphraseRequired
        case decryptionFailed
        case decompressionFailed
        case cancelled
    }

    public var stream: Data
    public var sha256Prefix: String
    public var flags: PacketFlags
    public var protocolVersion: Int
    public var originalSize: Int
    public var passphrase: String
    public var context: String

    public init(stream: Data, sha256Prefix: String, flags: PacketFlags, protocolVersion: Int,
                originalSize: Int, passphrase: String, context: String) {
        self.stream = stream
        self.sha256Prefix = sha256Prefix
        self.flags = flags
        self.protocolVersion = protocolVersion
        self.originalSize = originalSize
        self.passphrase = passphrase
        self.context = context
    }

    public var needsDecryption: Bool { flags.contains(.encryptedAESGCM) }

    /// Synchronous pipeline; call it from a background task.
    public func finalize() -> Result<Data, Failure> {
        if !sha256Prefix.isEmpty && !DataCompressor.verifySHA256(stream, expectedHexOrPrefix: sha256Prefix) {
            return .failure(.checksumMismatch)
        }
        let decrypted: Data
        if needsDecryption {
            guard !passphrase.isEmpty else { return .failure(.passphraseRequired) }
            guard !Task.isCancelled else { return .failure(.cancelled) }
            do {
                decrypted = try EncryptedPayloadEnvelope.unpackBinary(
                    packed: stream, passphrase: passphrase, context: context)
            } catch {
                return .failure(.decryptionFailed)
            }
        } else {
            decrypted = stream
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let isCompressed = protocolVersion == 1 ? true : flags.contains(.zlibCompressed)
        guard let data = DataCompressor.decompressBounded(
            decrypted, isCompressed: isCompressed, expectedSize: originalSize) else {
            return .failure(.decompressionFailed)
        }
        return .success(data)
    }

    /// Runs `finalize()` on a background executor. Cancelling the calling task
    /// cancels the work: it stops before the KDF or decompression step it has
    /// not started yet, and reports `.cancelled`.
    public func finalizeInBackground() async -> Result<Data, Failure> {
        let work = Task.detached(priority: .userInitiated) { self.finalize() }
        return await withTaskCancellationHandler {
            let result = await work.value
            return Task.isCancelled ? .failure(.cancelled) : result
        } onCancel: {
            work.cancel()
        }
    }
}

@MainActor
@Observable
public final class ReceiverViewModel {
    // MARK: - Current Transfer State
    public var activeFileID: String?
    public var fileName: String = ""
    public var originalSize: Int = 0
    public var sha256Prefix: String = ""
    public var totalChunks: Int = 0
    public var activeFlags: PacketFlags = [.zlibCompressed]
    public var activeProtocolVersion: Int = 1
    public var decryptionPassphrase: String = ""

    // 수신된 청크 딕셔너리 [chunkIndex: Data]
    public var receivedChunks: [Int: Data] = [:]
    public var receivedIndices: Set<Int> = []
    public var fountainDecoder: FountainDecoder?

    // 진행률 및 상태
    public var isReceiving: Bool = false
    public var transferStartTime: Date?
    public var lastPacketReceiveTime: Date?
    public var scanRateFPS: Double = 0.0

    // 완료된 파일
    public var completedFile: TransferredFileInfo?
    public var showCompletionSheet: Bool = false
    #if os(macOS)
    public var statusMessage: String = "카메라를 아이폰 화면의 QR 코드에 비춰주세요"
    #else
    public var statusMessage: String = "카메라를 맥 화면의 QR 코드에 비춰주세요"
    #endif
    public var errorMessage: String?
    /// True while a completed stream is being decrypted off the main actor.
    public private(set) var isDecrypting: Bool = false

    // 백그라운드 복호화/압축 해제 작업과 세대 번호 (reset 또는 새 전송이면 결과를 버림)
    private var finalizeTask: Task<Void, Never>?
    private var finalizeGeneration: Int = 0

    // FPS 계산용 카운터
    private var scanTimestamps: [Date] = []

    public init() {}

    public var progress: Double {
        guard totalChunks > 0 else { return 0 }
        return Double(receivedCount) / Double(totalChunks)
    }

    public var receivedCount: Int {
        if let decoder = fountainDecoder {
            return decoder.rank
        }
        return receivedChunks.count
    }

    public var missingIndices: [Int] {
        guard totalChunks > 0 else { return [] }
        if let decoder = fountainDecoder {
            let remaining = max(0, totalChunks - decoder.rank)
            return Array(0..<remaining)
        }
        return (0..<totalChunks).filter { !receivedIndices.contains($0) }
    }

    public var missingChunksSummary: String {
        if let decoder = fountainDecoder {
            let remaining = max(0, decoder.sourceBlocks - decoder.rank)
            if remaining == 0 {
                return "모든 파운틴 블록 복원 완료"
            }
            return "추가 필요 파운틴 드롭릿: \(remaining)개"
        }
        let missing = missingIndices
        if missing.isEmpty {
            return "모든 청크 수신 완료"
        }
        if missing.count <= 6 {
            return "남은 청크: #" + missing.map(String.init).joined(separator: ", #")
        } else {
            return "남은 청크: \(missing.count)개"
        }
    }

    public var formattedOriginalSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(originalSize), countStyle: .file)
    }

    // MARK: - Processing Scanned Codes

    public func processScannedCode(_ text: String) {
        if text.hasPrefix(FountainDroplet.magicHeader + "|") {
            guard let droplet = FountainDroplet.deserialize(from: text) else {
                return
            }
            processFountainDroplet(droplet)
            return
        }

        guard let packet = TransferPacket.deserialize(from: text) else {
            return
        }

        recordScanEvent()

        // 새 전송 세션 시작 감지
        if activeFileID != packet.fileID || fountainDecoder != nil {
            startNewSession(with: packet)
        } else if packet.totalChunks != totalChunks || packet.originalSize != originalSize {
            return
        }

        // 이미 받은 청크인지 확인
        if receivedIndices.contains(packet.chunkIndex) {
            return
        }

        // 청크 저장
        receivedChunks[packet.chunkIndex] = packet.payloadData
        receivedIndices.insert(packet.chunkIndex)
        lastPacketReceiveTime = Date()

        triggerLightHaptic()
        statusMessage = "수신 중: \(receivedChunks.count) / \(totalChunks) 프레임 (\(Int(progress * 100))%)"

        // 완료 여부 검사
        if receivedChunks.count == totalChunks {
            assembleAndFinalize()
        }
    }

    private func processFountainDroplet(_ droplet: FountainDroplet) {
        recordScanEvent()

        if activeFileID != droplet.fileID || fountainDecoder == nil {
            cancelPendingWork()
            activeFileID = droplet.fileID
            fileName = droplet.fileName
            originalSize = droplet.originalSize
            sha256Prefix = droplet.sha256Hex
            totalChunks = droplet.sourceBlocks
            activeFlags = droplet.flags
            activeProtocolVersion = 2
            receivedChunks = [:]
            receivedIndices = []
            fountainDecoder = FountainDecoder(
                fileID: droplet.fileID,
                sourceBlocks: droplet.sourceBlocks,
                blockSize: droplet.blockSize,
                streamLength: droplet.streamLength,
                originalSize: droplet.originalSize,
                sha256Hex: droplet.sha256Hex
            )
            isReceiving = true
            transferStartTime = Date()
            completedFile = nil
            errorMessage = nil
            statusMessage = "새로운 파운틴 파일 전송 감지: \(droplet.fileName)"
            triggerMediumHaptic()
        }

        guard var decoder = fountainDecoder else { return }
        let prevRank = decoder.rank
        guard decoder.ingest(droplet) else { return }
        fountainDecoder = decoder

        if decoder.rank > prevRank {
            receivedIndices = Set(0..<decoder.rank)
            lastPacketReceiveTime = Date()
            triggerLightHaptic()
            statusMessage = "파운틴 수신 중: \(decoder.rank) / \(totalChunks) 블록 (\(Int(progress * 100))%)"
        }

        // 이미 완료됐거나 복호화 중이면 남은 드롭릿으로 다시 복호화하지 않음
        if completedFile == nil, finalizeTask == nil, let streamData = decoder.reconstructedStream() {
            finalizeReconstructedStream(streamData)
        }
    }

    private func startNewSession(with packet: TransferPacket) {
        cancelPendingWork()
        activeFileID = packet.fileID
        fileName = packet.fileName
        originalSize = packet.originalSize
        sha256Prefix = packet.sha256Prefix
        totalChunks = packet.totalChunks
        activeFlags = packet.flags
        activeProtocolVersion = packet.protocolVersion
        fountainDecoder = nil
        receivedChunks = [:]
        receivedIndices = []
        isReceiving = true
        transferStartTime = Date()
        completedFile = nil
        errorMessage = nil
        statusMessage = "새로운 파일 전송 감지: \(packet.fileName)"

        triggerMediumHaptic()
    }

    private func assembleAndFinalize() {
        statusMessage = "데이터 조립 및 무결성 검증 중..."

        // 0부터 totalChunks-1까지 정렬하여 압축 데이터 병합
        var fullStreamData = Data()
        for i in 0..<totalChunks {
            guard let chunk = receivedChunks[i] else {
                errorMessage = "누락된 청크가 있습니다 (#\(i))"
                return
            }
            fullStreamData.append(chunk)
        }

        finalizeReconstructedStream(fullStreamData)
    }

    private func finalizeReconstructedStream(_ fullStreamData: Data) {
        guard let startTime = transferStartTime, finalizeTask == nil else { return }
        let duration = max(0.1, Date().timeIntervalSince(startTime))

        let finalizer = ReceivedStreamFinalizer(
            stream: fullStreamData,
            sha256Prefix: sha256Prefix,
            flags: activeFlags,
            protocolVersion: activeProtocolVersion,
            originalSize: originalSize,
            passphrase: decryptionPassphrase,
            context: activeFileID ?? ""
        )
        if finalizer.needsDecryption && finalizer.passphrase.isEmpty {
            errorMessage = "암호화된 전송입니다. 복호화 패스프레이즈가 필요합니다."
            statusMessage = "복호화 패스프레이즈 필요"
            return
        }

        isDecrypting = finalizer.needsDecryption
        statusMessage = finalizer.needsDecryption ? "복호화 중…" : "데이터 검증 및 압축 해제 중…"
        finalizeGeneration += 1
        let generation = finalizeGeneration
        let fileID = activeFileID ?? UUID().uuidString
        let name = fileName

        // PBKDF2 (약 0.2초)와 압축 해제는 백그라운드에서, 결과는 메인 액터에서 반영
        finalizeTask = Task { [weak self] in
            let result = await finalizer.finalizeInBackground()
            guard let self, !Task.isCancelled, generation == self.finalizeGeneration else { return }
            self.finalizeTask = nil
            self.isDecrypting = false
            self.publishFinalizeResult(result, fileID: fileID, name: name, duration: duration)
        }
    }

    private func publishFinalizeResult(
        _ result: Result<Data, ReceivedStreamFinalizer.Failure>,
        fileID: String, name: String, duration: TimeInterval
    ) {
        switch result {
        case .failure(.checksumMismatch):
            errorMessage = "데이터 체크섬 불일치 (전송 오류)"
            statusMessage = "체크섬 검증 실패"
        case .failure(.passphraseRequired):
            errorMessage = "암호화된 전송입니다. 복호화 패스프레이즈가 필요합니다."
            statusMessage = "복호화 패스프레이즈 필요"
        case .failure(.decryptionFailed):
            errorMessage = "AES-GCM 복호화 및 인증 실패"
            statusMessage = "복호화 실패"
        case .failure(.decompressionFailed):
            errorMessage = "파일 압축 해제 실패"
            statusMessage = "압축 해제 실패"
        case .failure(.cancelled):
            break
        case .success(let finalData):
            let fileInfo = TransferredFileInfo(
                id: fileID,
                name: name,
                size: finalData.count,
                data: finalData,
                transferDuration: duration
            )
            completedFile = fileInfo
            showCompletionSheet = true
            isReceiving = false
            statusMessage = "전송 완료! (\(fileInfo.formattedSize), \(String(format: "%.1f", duration))초)"
            triggerSuccessFeedback()
        }
    }

    /// Cancels an in-flight decrypt and discards its result. Called by `reset()`,
    /// when a new transfer starts, and when the receiver view goes away.
    public func cancelPendingWork() {
        guard let task = finalizeTask else { return }
        task.cancel()
        finalizeTask = nil
        finalizeGeneration += 1
        isDecrypting = false
        statusMessage = "복호화 취소됨"
    }

    /// Starts finalizing again if every chunk is in but no result was published,
    /// e.g. after `cancelPendingWork()` or after a failed decrypt.
    public func finalizeIfReady() {
        guard isReceiving, completedFile == nil, finalizeTask == nil else { return }
        if let decoder = fountainDecoder {
            if let stream = decoder.reconstructedStream() {
                finalizeReconstructedStream(stream)
            }
        } else if totalChunks > 0 && receivedChunks.count == totalChunks {
            assembleAndFinalize()
        }
    }

    /// Waits for the in-flight finalize work, if any (for tests and callers that
    /// need the outcome).
    public func waitForPendingWork() async {
        await finalizeTask?.value
    }

    public func reset() {
        cancelPendingWork()
        activeFileID = nil
        fileName = ""
        originalSize = 0
        sha256Prefix = ""
        totalChunks = 0
        activeFlags = [.zlibCompressed]
        activeProtocolVersion = 1
        fountainDecoder = nil
        receivedChunks.removeAll()
        receivedIndices.removeAll()
        isReceiving = false
        transferStartTime = nil
        completedFile = nil
        errorMessage = nil
        #if os(macOS)
        statusMessage = "카메라를 아이폰 화면의 QR 코드에 비춰주세요"
        #else
        statusMessage = "카메라를 맥 화면의 QR 코드에 비춰주세요"
        #endif
    }

    private func recordScanEvent() {
        let now = Date()
        scanTimestamps.append(now)
        // 최근 1초 내 타임스탬프만 유지
        scanTimestamps = scanTimestamps.filter { now.timeIntervalSince($0) <= 1.0 }
        scanRateFPS = Double(scanTimestamps.count)
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        let impact = UIImpactFeedbackGenerator(style: .light)
        impact.impactOccurred()
        #endif
    }

    private func triggerMediumHaptic() {
        #if os(iOS)
        let impact = UIImpactFeedbackGenerator(style: .medium)
        impact.impactOccurred()
        #endif
    }

    private func triggerSuccessFeedback() {
        #if os(iOS)
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        #elseif os(macOS)
        NSSound.beep()
        #endif
    }
}
