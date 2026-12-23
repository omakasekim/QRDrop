import SwiftUI
import UniformTypeIdentifiers
import AVKit
import Photos

#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

public struct ReceiverView: View {
    @Bindable var viewModel: ReceiverViewModel
    @State private var passphrase: String = ""
    
    public init(viewModel: ReceiverViewModel) {
        self.viewModel = viewModel
    }
    
    public var body: some View {
        ZStack {
            // 카메라 뷰파인더
            CameraScannerView { code in
                viewModel.processScannedCode(code)
            }
            .ignoresSafeArea()
            
            // 상/하단 오버레이 HUD
            VStack {
                // 상단 HUD: 수신 상태
                topHUDView
                    .padding(.top, 12)
                    .padding(.horizontal, 16)
                
                Spacer()
                
                // 하단 HUD: 청크 수신 진행 상태 및 비트맵 맵
                bottomStatusCard
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
            }
        }
        .keepsScreenOn("receiver", while: true)
        .onAppear {
            viewModel.onFeedback = { Self.play($0) }
            viewModel.finalizeIfReady()
        }
        .onDisappear {
            viewModel.cancelPendingWork()
        }
        .sheet(isPresented: $viewModel.showCompletionSheet) {
            if viewModel.completedFile != nil { viewModel.reset() }
        } content: {
            if let file = viewModel.completedFile {
                CompletedFileSheet(file: file)
            }
        }
    }
    
    private static func play(_ feedback: ReceiverViewModel.Feedback) {
        #if os(iOS)
        switch feedback {
        case .transferFound: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .progress: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .completed: UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        #elseif os(macOS)
        if feedback == .completed { NSSound.beep() }
        #endif
    }
    
    private func submitPassphrase() {
        viewModel.decryptionPassphrase = passphrase
        passphrase = ""
        viewModel.finalizeIfReady()
    }
    
    private func copy(_ text: String) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }
    
    // MARK: - Top HUD
    
    private var topHUDView: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                // 실시간 스캔 속도 표시
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.scanRateFPS > 0 ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text("\(Int(viewModel.scanRateFPS)) FPS")
                        .font(.system(.caption, design: .monospaced, weight: .bold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                
                Spacer()
                
                if viewModel.isReceiving || viewModel.isIgnoringFinishedTransfer {
                    Button("초기화") {
                        viewModel.reset()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.7), in: Capsule())
                }
            }
            
            // 파일 정보 & 프로그레스
            if viewModel.isReceiving {
                VStack(spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(viewModel.fileName)
                                .font(.subheadline.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            
                            Text("\(viewModel.formattedOriginalSize) | 총 \(viewModel.totalChunks)개 프레임")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        
                        Spacer()
                        
                        Text("\(Int(viewModel.progress * 100))%")
                            .font(.system(.title3, design: .rounded, weight: .black))
                            .foregroundStyle(.cyan)
                    }
                    
                    ProgressView(value: viewModel.progress)
                        .tint(.cyan)
                }
                .padding(14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }
    
    // MARK: - Bottom Status Card
    
    private var bottomStatusCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                if viewModel.isDecrypting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
                Text(viewModel.statusMessage)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
            }
            
            if viewModel.totalChunks > 0 {
                // 실시간 청크 수신 매트릭스 그리드
                ChunkMatrixView(
                    totalChunks: viewModel.totalChunks,
                    receivedIndices: viewModel.receivedIndices
                )
                .frame(maxHeight: 100)
                
                Text(viewModel.missingChunksSummary)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            
            if viewModel.isReceiving, viewModel.isEncrypted, !viewModel.isDecrypting,
               viewModel.needsPassphrase || viewModel.decryptionPassphrase.isEmpty {
                HStack {
                    SecureField("패스프레이즈", text: $passphrase)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submitPassphrase() }
                    Button("확인") { submitPassphrase() }
                        .buttonStyle(.borderedProminent)
                        .disabled(passphrase.isEmpty)
                }
            }
            
            if let text = viewModel.scannedText {
                // 링크라도 자동으로 열지 않고 내용만 보여줌
                ScrollView {
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                HStack {
                    Button("복사") { copy(text) }
                        .buttonStyle(.borderedProminent)
                    Button("지우기") { viewModel.scannedText = nil }
                        .buttonStyle(.bordered)
                }
            }
            
            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

// MARK: - Chunk Matrix View (청크 수신 비트맵 시각화)

struct ChunkMatrixView: View {
    let totalChunks: Int
    let receivedIndices: Set<Int>
    
    var body: some View {
        let displayCount = min(totalChunks, 150)
        let columns = [GridItem(.adaptive(minimum: 12, maximum: 16), spacing: 4)]
        
        ScrollView {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(0..<displayCount, id: \.self) { index in
                    let isReceived = receivedIndices.contains(index)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(isReceived ? Color.cyan : Color.white.opacity(0.18))
                        .frame(height: 12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(isReceived ? Color.white.opacity(0.6) : Color.clear, lineWidth: 0.5)
                        )
                }
            }
            .padding(4)
        }
    }
}

// MARK: - Completed File Sheet

struct CompletedFileSheet: View {
    let file: TransferredFileInfo
    
    @Environment(\.dismiss) private var dismiss
    @State private var saveMessage: String?
    @State private var saveFailed = false
    @State private var isExporting = false
    /// Copy for sharing and video preview; removed when the sheet closes.
    @State private var temporaryCopy: URL?
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                // 성공 헤더
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.green.opacity(0.15))
                            .frame(width: 80, height: 80)
                        
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 52))
                            .foregroundStyle(.green)
                    }
                    
                    Text("파일 수신 완료!")
                        .font(.title2.bold())
                    
                    Text("체크섬이 일치합니다. 닫으면 저장하지 않은 파일은 사라집니다.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 16)
                
                // 파일 정보 카드
                VStack(spacing: 12) {
                    HStack {
                        Text("파일명")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(file.name)
                            .bold()
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .minimumScaleFactor(0.75)
                    }
                    
                    Divider()
                    
                    HStack {
                        Text("파일 크기")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(file.formattedSize)
                            .bold()
                    }
                    
                    Divider()
                    
                    HStack {
                        Text("소요 시간")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.1f초", file.transferDuration))
                            .bold()
                    }
                    
                    Divider()
                    
                    HStack {
                        Text("평균 전송 속도")
                            .foregroundStyle(.secondary)
                        Spacer()
                        let speedKBps = (Double(file.size) / 1024.0) / max(0.1, file.transferDuration)
                        Text(String(format: "%.1f KB/s", speedKBps))
                            .bold()
                            .foregroundStyle(.blue)
                    }
                }
                .font(.subheadline)
                .padding(16)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 20)
                
                // 미리보기 영역 (텍스트 또는 이미지인 경우)
                previewSection
                    .padding(.horizontal, 20)
                
                Spacer()
                
                if let saveMessage {
                    Text(saveMessage)
                        .font(.footnote.bold())
                        .foregroundStyle(saveFailed ? .red : .green)
                        .multilineTextAlignment(.center)
                }
                
                // 동작 버튼
                HStack(spacing: 14) {
                    Button {
                        saveFileToDisk()
                    } label: {
                        Label("파일로 저장", systemImage: "square.and.arrow.down.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    
                    if let temporaryCopy {
                        ShareLink(
                            item: temporaryCopy,
                            preview: SharePreview(file.name, image: Image(systemName: "doc.fill"))
                        ) {
                            Label("공유", systemImage: "square.and.arrow.up")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            .navigationTitle("수신 완료")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") {
                        dismiss()
                    }
                }
            }
        }
        // 저장 전에 실수로 쓸어내려 파일을 잃지 않도록 [닫기]로만 닫음
        .interactiveDismissDisabled()
        .onAppear {
            guard temporaryCopy == nil else { return }
            do {
                temporaryCopy = try ReceivedFileStore.temporaryCopy(of: file)
            } catch {
                report("공유용 사본을 만들지 못했습니다: \(error.localizedDescription)", failed: true)
            }
        }
        .onDisappear {
            if let temporaryCopy { ReceivedFileStore.removeTemporaryCopy(temporaryCopy) }
        }
        #if os(iOS)
        .fileExporter(
            isPresented: $isExporting,
            document: ReceivedDocument(data: file.data),
            contentType: UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data,
            defaultFilename: file.name
        ) { result in
            switch result {
            case .success: report("파일을 저장했습니다.", failed: false)
            case .failure(let error): report("저장 실패: \(error.localizedDescription)", failed: true)
            }
        }
        #endif
    }
    
    private func report(_ message: String, failed: Bool) {
        saveMessage = message
        saveFailed = failed
    }
    
    private var isVideoFile: Bool {
        let lower = file.name.lowercased()
        return lower.hasSuffix(".mp4") || lower.hasSuffix(".mov") || lower.hasSuffix(".m4v") || lower.hasSuffix(".avi")
    }

    @ViewBuilder
    private var previewSection: some View {
        if isVideoFile {
            if let temporaryCopy { videoPreviewSection(temporaryCopy) }
        } else if let stringContent = file.textPreview(), !file.name.lowercased().hasSuffix(".pdf") {
            VStack(alignment: .leading, spacing: 6) {
                Text("미리보기")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                
                ScrollView {
                    Text(stringContent)
                        .font(.system(.caption, design: .monospaced))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }
        } else {
            imagePreviewSection
        }
    }
    
    private func videoPreviewSection(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("동영상 미리보기")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "film.fill")
                    .foregroundStyle(.purple)
            }
            VideoPlayer(player: AVPlayer(url: url))
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
    
    @ViewBuilder
    private var imagePreviewSection: some View {
        #if canImport(AppKit)
        if let nsImage = NSImage(data: file.data) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 140)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        #elseif canImport(UIKit)
        if let uiImage = UIImage(data: file.data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 140)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        #endif
    }
    
    private func saveFileToDisk() {
        #if os(macOS)
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = file.name
        savePanel.canCreateDirectories = true
        savePanel.begin { response in
            if response == .OK, let targetURL = savePanel.url {
                do {
                    try file.data.write(to: targetURL, options: .atomic)
                    report("파일을 저장했습니다.", failed: false)
                } catch {
                    report("저장 실패: \(error.localizedDescription)", failed: true)
                }
            }
        }
        #elseif os(iOS)
        guard isVideoFile, let temporaryCopy else {
            isExporting = true
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                // 사진 접근이 거부되면 파일 앱에 저장
                DispatchQueue.main.async { isExporting = true }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: temporaryCopy)
            } completionHandler: { success, error in
                DispatchQueue.main.async {
                    if success {
                        report("동영상을 사진 앱에 저장했습니다.", failed: false)
                    } else {
                        report("사진 앱에 저장하지 못했습니다: \(error?.localizedDescription ?? "알 수 없음")", failed: true)
                    }
                }
            }
        }
        #endif
    }
}

#if os(iOS)
/// The received bytes as they are, for the Files exporter.
struct ReceivedDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
#endif
