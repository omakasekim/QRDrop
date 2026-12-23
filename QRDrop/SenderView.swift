import SwiftUI
import UniformTypeIdentifiers
#if canImport(PhotosUI)
import PhotosUI
#endif

public struct SenderView: View {
    @Bindable var viewModel: SenderViewModel
    
    @State private var isDropTargeted: Bool = false
    @State private var showFilePicker: Bool = false
    #if canImport(PhotosUI)
    @State private var selectedPhotoItem: PhotosPickerItem?
    #endif
    
    public init(viewModel: SenderViewModel) {
        self.viewModel = viewModel
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            // 상단 서브 세그먼트 (텍스트 직접 입력 vs 모든 파일/사진 전송)
            Picker("입력 방식", selection: $viewModel.inputMode) {
                ForEach(SenderViewModel.InputMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 8)
            
            switch viewModel.inputMode {
            case .text:
                directTextInputView
            case .file:
                fileTransferModeView
            }
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.item, .content, .data, .image, .pdf, .movie, .video, .quickTimeMovie, .mpeg4Movie],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    viewModel.processFile(at: url)
                }
            case .failure(let error):
                viewModel.errorMessage = "파일 선택 실패: \(error.localizedDescription)"
            }
        }
        .keepsScreenOn("sender", while: viewModel.isPlaying, bright: true)
        .onDisappear {
            viewModel.stopPlayback()
            viewModel.stopAutoPage()
        }
        #if canImport(PhotosUI)
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let item = newItem else { return }
            selectedPhotoItem = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    viewModel.errorMessage = "앨범에서 항목을 읽지 못했습니다."
                    return
                }
                do {
                    let isVideo = item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) })
                    // 내용은 바꾸지 않으므로 확장자도 실제 형식을 따름
                    let ext = item.supportedContentTypes.lazy.compactMap(\.preferredFilenameExtension).first
                        ?? (isVideo ? "mov" : "jpg")
                    let prefix = isVideo ? "동영상" : "사진"
                    let name = "\(prefix)_\(Int(Date().timeIntervalSince1970)).\(ext)"
                    await MainActor.run {
                        self.viewModel.prepareFile(name: name, data: data)
                    }
                }
            }
        }
        #endif
    }
    
    // MARK: - 1. 텍스트 직접 입력 뷰 (실시간 QR 생성)
    
    private var directTextInputView: some View {
        ViewThatFits(in: .horizontal) {
            // 가로가 넓은 Mac / iPad 화면: 좌우 배치
            HStack(spacing: 16) {
                textInputArea
                    .frame(minWidth: 260)
                    .padding(.leading, 16)
                    .padding(.bottom, 12)
                
                qrCodePreviewArea(maxSize: 320)
                    .frame(width: 320)
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
            }
            
            // 세로가 좁은 iPhone 화면: 상하 스크롤 배치
            ScrollView {
                VStack(spacing: 14) {
                    qrCodePreviewArea(maxSize: 260)
                        .frame(maxWidth: .infinity)
                    
                    textInputArea
                        .frame(minHeight: 180)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 20)
            }
        }
    }
    
    private var textInputArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("보낼 텍스트 입력", systemImage: "pencil.line")
                    .font(.subheadline.bold())
                Spacer()
                Text("\(viewModel.directTextInput.count)자")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            
            TextEditor(text: $viewModel.directTextInput)
                .font(.system(.body, design: .monospaced))
                .padding(8)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )
            
            // 퀵 액션 버튼
            HStack(spacing: 8) {
                Button {
                    viewModel.pasteFromClipboard()
                } label: {
                    Label("붙여넣기", systemImage: "doc.on.clipboard")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                
                Button {
                    viewModel.directTextInput = "https://"
                } label: {
                    Label("URL", systemImage: "link")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                
                Spacer()
                
                Button(role: .destructive) {
                    viewModel.clearDirectText()
                } label: {
                    Text("지우기")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
            }
        }
    }
    
    private func qrCodePreviewArea(maxSize: CGFloat) -> some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.12), radius: 14, x: 0, y: 6)
                
                if let qr = viewModel.currentQRImage {
                    Image(decorative: qr, scale: 1.0)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .padding(16)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text("텍스트를 입력하면\nQR 코드가 실시간 생성됩니다")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                }
            }
            .frame(maxWidth: maxSize, maxHeight: maxSize)
            
            if viewModel.totalPages > 1 {
                pageControls
            }
            
            HStack(spacing: 6) {
                Image(systemName: "camera.fill")
                    .foregroundStyle(.blue)
                    .font(.caption2)
                #if os(macOS)
                Text("아이폰 카메라나 QRDrop의 [받기]로 비추세요")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                #else
                Text("맥 QRDrop의 [받기]로 비추세요")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                #endif
            }
            Text("텍스트 QR은 암호화되지 않습니다. 화면을 찍는 카메라는 모두 읽을 수 있습니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - 2. 파일 전송 모드 뷰
    
    private var fileTransferModeView: some View {
        VStack(spacing: 0) {
            if viewModel.hasFile {
                binaryAnimationQRView
            } else {
                dropZoneView
            }
        }
    }
    
    // MARK: - 3. 긴 텍스트의 페이지 이동
    
    private var pageControls: some View {
        HStack(spacing: 12) {
            Button {
                viewModel.previousPage()
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.bordered)
            
            Button {
                viewModel.toggleAutoPage()
            } label: {
                Image(systemName: viewModel.isAutoPagePlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.bordered)
            
            Text("\(viewModel.currentPageIndex + 1) / \(viewModel.totalPages) 페이지")
                .font(.system(.caption, design: .monospaced, weight: .bold))
            
            Button {
                viewModel.nextPage()
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.bordered)
        }
    }
    
    // MARK: - 4. 모든 파일(사진, PDF, PPT 등) 고속 애니메이션 스트림 뷰
    
    private var binaryAnimationQRView: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 8) {
                // 상단 파일 정보 헤더 바
                HStack(spacing: 10) {
                    Image(systemName: fileIconName(for: viewModel.selectedFileName ?? ""))
                        .font(.title3)
                        .foregroundStyle(.purple)
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.selectedFileName ?? "파일")
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        
                        if let frames = viewModel.frameSource {
                            Text("\(ByteCountFormatter.string(fromByteCount: Int64(frames.originalSize), countStyle: .file)) | 최소 \(frames.minimumFrameCount)개 프레임 | \(frames.isEncrypted ? "암호화됨" : "암호화 안 됨")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("\(Int(viewModel.fps)) FPS에서 빨라도 \(Duration.seconds(viewModel.minimumDuration).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    
                    Spacer()
                    
                    Button {
                        viewModel.cancelFile()
                    } label: {
                        Label("다른 파일", systemImage: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 12)
                
                // 고속 QR 코드 디스플레이 영역 (모바일 화면에 맞춰 280x280으로 최적화)
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.12), radius: 14, x: 0, y: 6)
                    
                    if let qr = viewModel.currentQRImage {
                        Image(decorative: qr, scale: 1.0)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                            .padding(14)
                    } else if viewModel.needsPreparation {
                        Button("이 설정으로 보내기") {
                            viewModel.prepareAgain()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: 280, minHeight: 200, maxHeight: 280)
                
                // 프레임 이동 및 재생 토글 바
                HStack(spacing: 12) {
                    Button {
                        viewModel.previousFrame()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    
                    Button {
                        viewModel.togglePlayback()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                            Text(viewModel.isPlaying ? "자동 전송 중" : "일시 정지")
                        }
                        .font(.caption.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    
                    Text("프레임 \(viewModel.framePosition + 1)")
                        .font(.system(.caption, design: .monospaced, weight: .bold))
                    
                    Button {
                        viewModel.nextFrame()
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 12)
                
                // FPS 속도 조절 전용 컨트롤 패널
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "tortoise.fill")
                            .font(.title3)
                            .foregroundStyle(.green)
                        
                        Slider(value: $viewModel.fps, in: 2.0...60.0, step: 1.0)
                            .tint(.purple)
                        
                        Image(systemName: "hare.fill")
                            .font(.title3)
                            .foregroundStyle(.purple)
                        
                        Text("\(Int(viewModel.fps)) FPS")
                            .font(.system(.subheadline, design: .monospaced, weight: .black))
                            .foregroundStyle(.purple)
                            .frame(width: 58, alignment: .trailing)
                    }
                    .padding(.horizontal, 12)
                    
                    // 속도 프리셋 뱃지 버튼들 (1줄 맞춤, 30 FPS 고정 추가)
                    HStack(spacing: 6) {
                        speedPresetButton(fps: 15, title: "15 FPS")
                        speedPresetButton(fps: 30, title: "30 FPS 고정")
                        speedPresetButton(fps: 45, title: "45 FPS")
                        speedPresetButton(fps: 60, title: "60 FPS")
                    }
                    .padding(.horizontal, 8)
                }
                .padding(.vertical, 8)
                .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 12)
                
                sendOptions
                    .padding(.horizontal, 12)
                
                // 하단 안내 문구
                VStack(spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: "camera.viewfinder")
                            .foregroundStyle(.purple)
                            .font(.caption)
                        #if os(macOS)
                        Text("아이폰 QRDrop 앱의 [받기] 카메라로 비추세요!")
                            .font(.subheadline.bold())
                        #else
                        Text("맥 QRDrop 앱의 [받기] 카메라로 비추세요!")
                            .font(.subheadline.bold())
                        #endif
                    }
                    Text("받는 쪽에 완료가 표시될 때까지 계속 재생하세요. 중간부터 비춰도 됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }
            .padding(.bottom, 16)
        }
    }
    
    @ViewBuilder
    private func speedPresetButton(fps: Double, title: String) -> some View {
        let isSelected = Int(viewModel.fps) == Int(fps)
        if isSelected {
            Button {
                viewModel.fps = fps
            } label: {
                Text(title)
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                viewModel.fps = fps
            } label: {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
        }
    }
    
    // MARK: - 전송 옵션 (암호화, 사진 줄이기)
    
    private var sendOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            SecureField("패스프레이즈 (비우면 암호화하지 않음)", text: $viewModel.passphrase)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if viewModel.needsPreparation { viewModel.prepareAgain() } }
            Text("암호화해도 파일 이름과 크기는 화면을 찍는 카메라에 보입니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Toggle("사진을 1000픽셀 JPEG로 줄여 보내기 (원본과 달라짐)", isOn: $viewModel.shrinksPhotos)
                .font(.caption)
        }
    }
    
    // MARK: - 5. Drop Zone View (모든 파일 지원)
    
    private var dropZoneView: some View {
        VStack(spacing: 16) {
            Spacer()
            
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(isDropTargeted ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
                
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                        style: StrokeStyle(lineWidth: isDropTargeted ? 3 : 2, dash: [8, 6])
                    )
                
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.15))
                            .frame(width: 72, height: 72)
                        
                        Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "doc.badge.plus")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.accentColor)
                            .scaleEffect(isDropTargeted ? 1.15 : 1.0)
                            .animation(.spring(response: 0.3), value: isDropTargeted)
                    }
                    
                    VStack(spacing: 6) {
                        #if os(macOS)
                        Text("전송할 파일이나 사진을 드롭하세요")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        
                        Text("사진, PDF, PPT, Word, Excel, 코드, 압축파일 등 모든 형식을 원본 그대로 보냅니다.\n1MB에 약 1분 이상 걸리므로 작은 파일에 알맞습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        #else
                        Text("맥으로 보낼 파일이나 사진을 선택하세요")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        
                        Text("사진 보관함, PDF, PPT, 문서 등 모든 파일을 선택할 수 있습니다.\n맥 카메라로 비추면 바로 복원되어 저장됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        #endif
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    
                    // 전송 속도 퀵 설정 패널 (파일 선택 전에도 30 FPS 고정 등 설정 가능)
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "tortoise.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            
                            Slider(value: $viewModel.fps, in: 2.0...60.0, step: 1.0)
                                .tint(.purple)
                            
                            Image(systemName: "hare.fill")
                                .font(.caption)
                                .foregroundStyle(.purple)
                            
                            Text("\(Int(viewModel.fps)) FPS")
                                .font(.system(.caption, design: .monospaced, weight: .black))
                                .foregroundStyle(.purple)
                                .frame(width: 52, alignment: .trailing)
                        }
                        
                        HStack(spacing: 6) {
                            speedPresetButton(fps: 15, title: "15 FPS")
                            speedPresetButton(fps: 30, title: "30 FPS 고정")
                            speedPresetButton(fps: 45, title: "45 FPS")
                            speedPresetButton(fps: 60, title: "60 FPS")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    
                    sendOptions
                    
                    // 파일 및 사진 선택 버튼들
                    HStack(spacing: 10) {
                        #if canImport(PhotosUI)
                        PhotosPicker(selection: $selectedPhotoItem, matching: .any(of: [.images, .videos])) {
                            Label("사진/영상 앨범", systemImage: "photo.badge.plus")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        #endif
                        
                        Button {
                            showFilePicker = true
                        } label: {
                            Label("모든 파일...", systemImage: "folder.badge.plus")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                        #if canImport(PhotosUI)
                        .buttonStyle(.bordered)
                        #else
                        .buttonStyle(.borderedProminent)
                        #endif
                        
                        Button {
                            viewModel.loadSampleFile()
                        } label: {
                            Label("샘플", systemImage: "sparkles")
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: 560, minHeight: 250)
            .padding(.horizontal, 14)
            .onDrop(of: [.fileURL, .item, .content, .data, .plainText, .utf8PlainText, .image, .pdf, .movie, .video, .quickTimeMovie, .mpeg4Movie], isTargeted: $isDropTargeted) { providers in
                handleDroppedItems(providers)
            }
            
            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            
            // 하단 특징 배지 3개
            HStack(spacing: 8) {
                FeatureBadge(icon: "film.stack.fill", title: "영상·모든 파일 지원", subtitle: "동영상·사진·PDF·PPT")
                FeatureBadge(icon: "wifi.slash", title: "100% 완전 오프라인", subtitle: "인터넷·블루투스 불필요")
                FeatureBadge(icon: "hare.fill", title: "초당 최대 60 FPS", subtitle: "카메라에 맞게 조절")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            
            Spacer()
        }
    }
    
    // MARK: - Drag & Drop Handler
    
    private func handleDroppedItems(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var targetURL: URL?
                if let url = item as? URL {
                    targetURL = url
                } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    targetURL = url
                }
                
                if let url = targetURL {
                    Task { @MainActor in
                        self.viewModel.processFile(at: url)
                    }
                }
            }
            return true
        }
        
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    Task { @MainActor in
                        self.viewModel.processFile(at: url)
                    }
                } else if let data = item as? Data {
                    Task { @MainActor in
                        let name = provider.suggestedName ?? "드롭된_사진.jpg"
                        self.viewModel.prepareFile(name: name, data: data)
                    }
                }
            }
            return true
        }
        
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                guard let text = text, let data = text.data(using: .utf8) else { return }
                Task { @MainActor in
                    self.viewModel.prepareFile(name: "드롭된_텍스트.txt", data: data)
                }
            }
            return true
        }
        
        if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) ||
            provider.hasItemConformingToTypeIdentifier(UTType.content.identifier) ||
            provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.item.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    Task { @MainActor in
                        self.viewModel.processFile(at: url)
                    }
                } else if let data = item as? Data {
                    Task { @MainActor in
                        let name = provider.suggestedName ?? "전송_파일"
                        self.viewModel.prepareFile(name: name, data: data)
                    }
                }
            }
            return true
        }
        
        return false
    }
    
    private func fileIconName(for filename: String) -> String {
        let lower = filename.lowercased()
        if lower.hasSuffix(".mp4") || lower.hasSuffix(".mov") || lower.hasSuffix(".m4v") || lower.hasSuffix(".avi") || lower.hasSuffix(".webm") {
            return "film.fill"
        } else if lower.hasSuffix(".pdf") {
            return "doc.richtext.fill"
        } else if lower.hasSuffix(".ppt") || lower.hasSuffix(".pptx") || lower.hasSuffix(".key") {
            return "presentation.fill"
        } else if lower.hasSuffix(".doc") || lower.hasSuffix(".docx") || lower.hasSuffix(".pages") {
            return "doc.text.fill"
        } else if lower.hasSuffix(".xls") || lower.hasSuffix(".xlsx") || lower.hasSuffix(".numbers") || lower.hasSuffix(".csv") {
            return "tablecells.fill"
        } else if lower.hasSuffix(".zip") || lower.hasSuffix(".tar") || lower.hasSuffix(".gz") {
            return "archivebox.fill"
        } else if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png") || lower.hasSuffix(".heic") {
            return "photo.fill"
        } else {
            return "doc.fill"
        }
    }
}

// MARK: - Feature Badge

struct FeatureBadge: View {
    let icon: String
    let title: String
    let subtitle: String
    
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(.blue)
            
            Text(title)
                .font(.caption.weight(.bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.center)
            
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}
