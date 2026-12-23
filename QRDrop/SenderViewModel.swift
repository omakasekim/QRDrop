#if canImport(UIKit)
import UIKit
#endif
import Foundation
import SwiftUI
import CoreGraphics
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

@MainActor
@Observable
public final class SenderViewModel {
    // MARK: - Input Mode
    public enum InputMode: String, CaseIterable, Identifiable {
        case text = "텍스트 직접 입력"
        case file = "파일 드롭 전송"
        
        public var id: String { rawValue }
    }
    
    public var inputMode: InputMode = .text {
        didSet {
            guard oldValue != inputMode else { return }
            // Both modes share one QR image: stop the other mode before it draws over this one.
            switch inputMode {
            case .text:
                stopPlayback()
                handleDirectTextChange()
            case .file:
                stopAutoPage()
                currentQRImage = nil
                if frameSource != nil { show(framePosition) }
            }
        }
    }
    
    // MARK: - Direct Text Input State
    public var directTextInput: String = "" {
        didSet {
            if inputMode == .text {
                handleDirectTextChange()
            }
        }
    }
    
    // MARK: - File State
    public var selectedFileName: String?
    public var originalFileSize: Int = 0
    public var fileTextContent: String?
    
    // 텍스트 페이지 분할 (긴 글/코드)
    public var textPages: [String] = []
    public var currentPageIndex: Int = 0
    public var isTextMode: Bool = true
    public var isAutoPagePlaying: Bool = false
    public var autoPageInterval: Double = 1.8
    private var autoPageTask: Task<Void, Never>?
    
    // QR 생성 이미지
    public var currentQRImage: CGImage?
    public var isProcessingFile: Bool = false
    public var errorMessage: String?
    
    // 파일 프레임 애니메이션: 프레임은 보여주기 직전에 하나씩 만들므로 파일이 커도 메모리가 늘지 않음
    public private(set) var frameSource: TransferFrameSource?
    /// Position in the endless frame sequence.
    public private(set) var framePosition: Int = 0
    public var isPlaying: Bool = false

    /// Send photos as a small JPEG instead of the original file. Off: every file is sent unchanged.
    public var shrinksPhotos: Bool = false {
        didSet { if oldValue != shrinksPhotos { settingsChanged() } }
    }
    /// Encrypts file transfers when not empty.
    public var passphrase: String = "" {
        didSet { if oldValue != passphrase { settingsChanged() } }
    }
    /// True if the options changed after the file was prepared. Nothing is shown until `prepareAgain()`.
    public private(set) var needsPreparation: Bool = false

    private var source: (name: String, load: @Sendable () throws -> Data)?
    private var prepareTask: Task<Void, Never>?
    private var generation = 0

    public var fps: Double = 30.0 {
        didSet {
            if isPlaying {
                startPlayback()
            }
        }
    }
    private var playbackTask: Task<Void, Never>?
    
    public init() {
        directTextInput = "안녕하세요! 맥(Mac)에서 입력한 텍스트가 아이폰 카메라로 즉시 전송되었습니다."
        handleDirectTextChange()
    }
    
    public var totalPages: Int {
        textPages.count
    }
    
    public var formattedOriginalSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(originalFileSize), countStyle: .file)
    }
    
    // MARK: - Direct Text Handling
    
    public func handleDirectTextChange() {
        let text = directTextInput
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            stopAutoPage()
            currentQRImage = nil
            textPages = []
            return
        }
        
        isTextMode = true
        
        let pages = Self.splitIntoPages(text)
        self.textPages = pages
        if pages.count < 2 { stopAutoPage() }
        self.currentPageIndex = min(self.currentPageIndex, max(0, pages.count - 1))
        updateTextPageQR()
    }
    
    /// Splits text into pages one QR code can hold. The limit counts UTF-8 bytes: a Korean character takes three.
    static func splitIntoPages(_ text: String, maxBytes: Int = 1_500) -> [String] {
        var pages: [String] = []
        var page = String.UnicodeScalarView()
        var bytes = 0
        func add(_ scalars: some Sequence<Unicode.Scalar>, count: Int) {
            if bytes + count > maxBytes, bytes > 0 {
                pages.append(String(page))
                page = String.UnicodeScalarView()
                bytes = 0
            }
            page.append(contentsOf: scalars)
            bytes += count
        }
        for character in text {
            let count = character.utf8.count
            if count <= maxBytes {
                add(character.unicodeScalars, count: count)
            } else {
                for scalar in character.unicodeScalars { add(CollectionOfOne(scalar), count: UTF8.width(scalar)) }
            }
        }
        if bytes > 0 { pages.append(String(page)) }
        return pages
    }
    
    public func pasteFromClipboard() {
        #if canImport(AppKit)
        if let clipboardString = NSPasteboard.general.string(forType: .string) {
            self.directTextInput = clipboardString
        }
        #elseif canImport(UIKit)
        if let clipboardString = UIPasteboard.general.string {
            self.directTextInput = clipboardString
        }
        #endif
    }
    
    public func clearDirectText() {
        self.directTextInput = ""
        self.currentQRImage = nil
        self.textPages = []
    }
    
    // MARK: - File Processing
    
    public func processFile(at url: URL) {
        prepare(name: url.lastPathComponent) {
            let isAccessGranted = url.startAccessingSecurityScopedResource()
            defer {
                if isAccessGranted {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            // 큰 파일은 메모리에 읽기 전에 거절
            if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > TransferPacket.defaultMaxOriginalSize {
                throw TransferEncodingError.fileTooLarge(limit: TransferPacket.defaultMaxOriginalSize)
            }
            return try Data(contentsOf: url)
        }
    }
    
    public func prepareFile(name: String, data: Data) {
        prepare(name: name) { data }
    }

    /// Starts over with the current options.
    public func prepareAgain() {
        guard let source else { return }
        prepare(name: source.name, load: source.load)
    }

    /// Stops sending and forgets the file.
    public func cancelFile() {
        stopPlayback()
        generation += 1
        prepareTask?.cancel()
        prepareTask = nil
        source = nil
        frameSource = nil
        framePosition = 0
        needsPreparation = false
        isProcessingFile = false
        selectedFileName = nil
        currentQRImage = nil
    }

    /// True from choosing a file until it is cancelled or cannot be prepared.
    public var hasFile: Bool { source != nil }

    /// Waits until the file last chosen is ready or has failed.
    public func waitForPreparation() async {
        await prepareTask?.value
    }

    /// The frames on screen no longer match the options. In particular nothing may keep playing
    /// unencrypted after a passphrase was typed.
    private func settingsChanged() {
        guard source != nil else { return }
        generation += 1
        prepareTask?.cancel()
        stopPlayback()
        frameSource = nil
        currentQRImage = nil
        isProcessingFile = false
        needsPreparation = true
    }

    private nonisolated struct Prepared: Sendable {
        let frames: TransferFrameSource
        let first: CGImage?
    }

    private func prepare(name: String, load: @escaping @Sendable () throws -> Data) {
        cancelFile()
        stopAutoPage()
        errorMessage = nil
        isProcessingFile = true
        source = (name, load)
        selectedFileName = name
        originalFileSize = 0
        isTextMode = false
        fileTextContent = nil
        textPages = []
        inputMode = .file

        let shrink = shrinksPhotos
        let secret = passphrase.isEmpty ? nil : passphrase
        let current = generation
        prepareTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Prepared, Error> in
                Result {
                    let original = try load()
                    let sent = (shrink ? PhotoShrinker.shrink(name: name, data: original) : nil) ?? (name, original)
                    let frames = try TransferFrameSource(fileName: sent.0, data: sent.1, passphrase: secret)
                    return Prepared(frames: frames, first: QRGenerator.makeFrame(from: frames.frame(at: 0)))
                }
            }.value
            // Another file was chosen, or this one cancelled, in the meantime.
            guard let self, current == self.generation else { return }
            self.isProcessingFile = false
            switch result {
            case .success(let prepared):
                self.frameSource = prepared.frames
                self.selectedFileName = prepared.frames.fileName
                self.originalFileSize = prepared.frames.originalSize
                self.currentQRImage = prepared.first
                self.startPlayback()
            case .failure(let error):
                self.source = nil
                self.selectedFileName = nil
                self.errorMessage = Self.message(for: error)
            }
        }
    }

    private static func message(for error: Error) -> String {
        switch error {
        case TransferEncodingError.fileTooLarge, TransferEncodingError.tooManyFrames:
            return "파일이 너무 큽니다. 압축한 크기로 약 42MB까지 보낼 수 있습니다."
        default:
            break
        }
        return "파일을 준비하지 못했습니다: \(error.localizedDescription)"
    }

    /// Shortest possible time for the whole file at the current speed, if the camera misses nothing.
    public var minimumDuration: TimeInterval {
        Double(frameSource?.minimumFrameCount ?? 0) / max(1, fps)
    }
    
    // MARK: - 텍스트 페이지 자동 넘김 및 수동 이동
    
    public func nextPage() {
        guard !textPages.isEmpty else { return }
        if currentPageIndex < textPages.count - 1 {
            currentPageIndex += 1
        } else {
            currentPageIndex = 0 // 순환 재생
        }
        updateTextPageQR()
    }
    
    public func previousPage() {
        guard !textPages.isEmpty else { return }
        if currentPageIndex > 0 {
            currentPageIndex -= 1
        } else {
            currentPageIndex = textPages.count - 1
        }
        updateTextPageQR()
    }
    
    public func toggleAutoPage() {
        if isAutoPagePlaying {
            stopAutoPage()
        } else {
            startAutoPage()
        }
    }
    
    public func startAutoPage() {
        guard textPages.count > 1 else { return }
        stopAutoPage()
        isAutoPagePlaying = true
        
        autoPageTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let interval = max(0.8, self.autoPageInterval)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                await MainActor.run {
                    self.nextPage()
                }
            }
        }
    }
    
    public func stopAutoPage() {
        isAutoPagePlaying = false
        autoPageTask?.cancel()
        autoPageTask = nil
    }
    
    private func updateTextPageQR() {
        guard currentPageIndex >= 0, currentPageIndex < textPages.count else { return }
        let pageText = textPages[currentPageIndex]
        currentQRImage = QRGenerator.shared.generateQRCode(from: pageText, targetSize: 650)
    }
    
    // MARK: - Playback Control (바이너리용)
    
    public func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            startPlayback()
        }
    }
    
    public func startPlayback() {
        guard frameSource != nil else { return }
        stopPlayback()
        isPlaying = true
        
        playbackTask = Task { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now
            while !Task.isCancelled {
                guard let self, let frames = self.frameSource else { return }
                let position = self.framePosition + 1
                // 다음 프레임은 메인 스레드 밖에서 렌더링
                let image = await Task.detached(priority: .userInitiated) {
                    QRGenerator.makeFrame(from: frames.frame(at: position))
                }.value
                deadline = max(clock.now, deadline.advanced(by: .seconds(1 / max(1, self.fps))))
                try? await clock.sleep(until: deadline)
                if Task.isCancelled { return }
                self.framePosition = position
                self.currentQRImage = image
            }
        }
    }
    
    public func stopPlayback() {
        isPlaying = false
        playbackTask?.cancel()
        playbackTask = nil
    }
    
    public func nextFrame() {
        show(framePosition + 1)
    }
    
    public func previousFrame() {
        show(max(0, framePosition - 1))
    }
    
    private func show(_ position: Int) {
        guard let frameSource else { return }
        stopPlayback()
        framePosition = position
        currentQRImage = QRGenerator.makeFrame(from: frameSource.frame(at: position))
    }
    
    public func loadSampleFile() {
        let sampleText = """
        [QRDrop 전송 성공]
        QR 프레임으로 전송된 텍스트입니다.
        - 전송 시간: \(Date().formatted())
        - 파일 형식: 텍스트
        """
        guard let data = sampleText.data(using: .utf8) else { return }
        prepareFile(name: "테스트_메모.txt", data: data)
    }
}
