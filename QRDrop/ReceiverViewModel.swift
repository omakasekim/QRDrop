import Foundation
import SwiftUI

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
    /// Moments the view may answer with a haptic or a sound. The model itself stays silent.
    public enum Feedback: Sendable {
        case transferFound, progress, completed
    }
    public var onFeedback: (@MainActor (Feedback) -> Void)?

    // MARK: - Current Transfer State
    private var store = TransferSessionStore()

    public var activeFileID: String? { store.active?.identity.fileID }
    public var fileName: String { store.active?.fileName ?? "" }
    public var originalSize: Int { store.active?.identity.originalSize ?? 0 }
    public var totalChunks: Int { store.active?.identity.totalChunks ?? 0 }
    public var isEncrypted: Bool { store.active?.flags.contains(.encryptedAESGCM) ?? false }
    /// Set before or during an encrypted transfer; then call `finalizeIfReady()`.
    public var decryptionPassphrase: String = ""
    /// True while a complete encrypted transfer waits for a (correct) passphrase.
    public private(set) var needsPassphrase: Bool = false

    /// Text of a scanned code that is not part of a file transfer.
    public var scannedText: String?

    /// Received chunks, or for a fountain transfer as many positions as blocks are known.
    public var receivedIndices: Set<Int> {
        guard let session = store.active else { return [] }
        return session.decoder == nil ? Set(session.chunks.keys) : Set(0..<session.receivedCount)
    }

    // 진행률 및 상태
    public var isReceiving: Bool = false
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
    /// The last finished transfer. Its sender usually keeps playing, so its frames are ignored until a reset.
    private var finishedIdentity: TransferIdentity?
    public private(set) var isIgnoringFinishedTransfer: Bool = false

    // FPS 계산용 카운터
    private var scanTimestamps: [Date] = []

    public init() {}

    public var progress: Double {
        guard totalChunks > 0 else { return 0 }
        return Double(receivedCount) / Double(totalChunks)
    }

    public var receivedCount: Int { store.active?.receivedCount ?? 0 }

    public var missingIndices: [Int] {
        guard let session = store.active else { return [] }
        if session.decoder != nil {
            return Array(0..<(session.identity.totalChunks - session.receivedCount))
        }
        return (0..<session.identity.totalChunks).filter { session.chunks[$0] == nil }
    }

    public var missingChunksSummary: String {
        if store.active?.decoder != nil {
            let remaining = totalChunks - receivedCount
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
        // A finished file stays until the user has saved or closed it.
        guard completedFile == nil else { return }
        guard let frame = TransferFrame(text) else {
            if !isReceiving, !text.isEmpty, !TransferFrame.hasFrameHeader(text), scannedText != text {
                scannedText = text
                statusMessage = "텍스트를 읽었습니다"
            }
            return
        }

        recordScanEvent()

        if frame.identity == finishedIdentity {
            if !isReceiving {
                isIgnoringFinishedTransfer = true
                statusMessage = "이미 받은 파일입니다. 다시 받으려면 초기화를 누르세요."
            }
            return
        }
        isIgnoringFinishedTransfer = false

        if store.active?.identity != frame.identity {
            if finalizeTask != nil {
                // A new transfer cancels a running decryption once. With two senders in view, doing so
                // every time would keep both from ever finishing.
                if store.active?.wasInterrupted == true {
                    store.addInBackground(frame)
                    return
                }
                store.active?.wasInterrupted = true
            }
            cancelPendingWork()
            let isNew = store.activate(for: frame)
            isReceiving = true
            needsPassphrase = false
            errorMessage = nil
            if isNew {
                scannedText = nil
                statusMessage = "새로운 파일 전송 감지: \(fileName)"
                onFeedback?(.transferFound)
            }
        }

        if store.active?.add(frame) == .progress {
            statusMessage = "수신 중: \(receivedCount) / \(totalChunks) (\(Int(progress * 100))%)"
            onFeedback?(.progress)
        }
        // 완료 여부 검사: 패스프레이즈를 기다리는 동안에는 프레임마다 다시 시도하지 않음
        if store.active?.isComplete == true, !needsPassphrase {
            finalizeIfReady()
        }
    }

    private func finalize(_ session: TransferSession, stream: Data) {
        let finalizer = ReceivedStreamFinalizer(
            stream: stream,
            sha256Prefix: session.identity.sha256,
            flags: session.flags,
            protocolVersion: session.identity.protocolVersion,
            originalSize: session.identity.originalSize,
            passphrase: decryptionPassphrase,
            context: session.identity.fileID
        )
        if finalizer.needsDecryption && finalizer.passphrase.isEmpty {
            askForPassphrase()
            return
        }

        needsPassphrase = false
        isDecrypting = finalizer.needsDecryption
        statusMessage = finalizer.needsDecryption ? "복호화 중…" : "데이터 검증 및 압축 해제 중…"
        finalizeGeneration += 1
        let generation = finalizeGeneration
        let duration = max(0.1, Date().timeIntervalSince(session.startedAt))

        // PBKDF2 (약 0.2초)와 압축 해제는 백그라운드에서, 결과는 메인 액터에서 반영
        finalizeTask = Task { [weak self] in
            let result = await finalizer.finalizeInBackground()
            guard let self, !Task.isCancelled, generation == self.finalizeGeneration else { return }
            self.finalizeTask = nil
            self.isDecrypting = false
            self.publishFinalizeResult(result, session: session, duration: duration)
        }
    }

    private func askForPassphrase() {
        needsPassphrase = true
        errorMessage = "암호화된 전송입니다. 복호화 패스프레이즈가 필요합니다."
        statusMessage = "복호화 패스프레이즈 필요"
    }

    private func publishFinalizeResult(
        _ result: Result<Data, ReceivedStreamFinalizer.Failure>,
        session: TransferSession, duration: TimeInterval
    ) {
        switch result {
        case .failure(.checksumMismatch):
            // The checksum does not say which frame was wrong, so all of them are read again.
            store.active?.discardCollected()
            errorMessage = "체크섬이 일치하지 않아 받은 데이터를 버렸습니다. 처음부터 다시 받는 중입니다."
            statusMessage = "체크섬 검증 실패"
        case .failure(.passphraseRequired):
            askForPassphrase()
        case .failure(.decryptionFailed):
            needsPassphrase = true
            errorMessage = "복호화하지 못했습니다. 패스프레이즈가 다르거나 데이터가 변조되었습니다."
            statusMessage = "복호화 실패"
        case .failure(.decompressionFailed):
            store.active?.discardCollected()
            errorMessage = "압축을 풀 수 없거나 크기가 선언과 달라 파일을 버렸습니다."
            statusMessage = "압축 해제 실패"
        case .failure(.cancelled):
            break
        case .success(let finalData):
            let fileInfo = TransferredFileInfo(
                id: session.identity.fileID,
                name: session.fileName,
                size: finalData.count,
                data: finalData,
                transferDuration: duration
            )
            store.active?.isFinished = true
            finishedIdentity = session.identity
            completedFile = fileInfo
            showCompletionSheet = true
            isReceiving = false
            errorMessage = nil
            statusMessage = "전송 완료! (\(fileInfo.formattedSize), \(String(format: "%.1f", duration))초)"
            onFeedback?(.completed)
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

    /// Finishes the transfer if every chunk is in but no result was published: after the last chunk, after
    /// `cancelPendingWork()`, or with a corrected `decryptionPassphrase`. Nothing has to be scanned again.
    public func finalizeIfReady() {
        guard isReceiving, completedFile == nil, finalizeTask == nil,
              let session = store.active, let stream = session.stream() else { return }
        finalize(session, stream: stream)
    }

    /// Waits for the in-flight finalize work, if any (for tests and callers that
    /// need the outcome).
    public func waitForPendingWork() async {
        await finalizeTask?.value
    }

    /// Forgets the current transfer. After a finished one its frames stay ignored, because the sender is
    /// probably still playing; a second reset allows receiving it again.
    public func reset() {
        cancelPendingWork()
        if completedFile == nil { finishedIdentity = nil }
        store.removeAll()
        isReceiving = false
        isIgnoringFinishedTransfer = false
        needsPassphrase = false
        decryptionPassphrase = ""
        completedFile = nil
        showCompletionSheet = false
        scannedText = nil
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
}
