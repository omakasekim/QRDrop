import SwiftUI

public enum TransferMode: String, CaseIterable, Identifiable {
    case sender
    case receiver
    
    public var id: String {
        switch self {
        case .sender: return "sender"
        case .receiver: return "receiver"
        }
    }
    
    public var icon: String {
        switch self {
        case .sender: return "qrcode"
        case .receiver: return "camera.viewfinder"
        }
    }
    
    public var title: String {
        #if os(macOS)
        switch self {
        case .sender: return "폰으로 보내기"
        case .receiver: return "폰에서 받기"
        }
        #else
        switch self {
        case .sender: return "맥으로 보내기"
        case .receiver: return "맥에서 받기"
        }
        #endif
    }
}

public struct ContentView: View {
    #if os(macOS)
    @State private var selectedMode: TransferMode = .sender
    #else
    @State private var selectedMode: TransferMode = .receiver
    #endif
    
    @State private var senderVM = SenderViewModel()
    @State private var receiverVM = ReceiverViewModel()
    @State private var isSimulating: Bool = false
    
    public init() {}
    
    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 상단 모드 세그먼트 스위처
                Picker("모드", selection: $selectedMode) {
                    ForEach(TransferMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.icon)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                
                Divider()
                
                // 모드별 화면
                Group {
                    switch selectedMode {
                    case .sender:
                        SenderView(viewModel: senderVM)
                    case .receiver:
                        ReceiverView(viewModel: receiverVM)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("QRDrop")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        runLoopbackSimulation()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isSimulating ? "arrow.triangle.2.circlepath.circle.fill" : "play.fill")
                            Text("가상 수신 테스트")
                        }
                        .font(.subheadline.bold())
                    }
                    .disabled(isSimulating)
                }
            }
            #if os(macOS)
            .frame(minWidth: 700, minHeight: 620)
            #endif
        }
    }
    
    private func runLoopbackSimulation() {
        isSimulating = true
        receiverVM.reset()
        selectedMode = .receiver
        
        let sampleData = """
        가상 수신 테스트입니다.
        
        이 파일은 카메라를 거치지 않았습니다. 앱 안에서 프레임으로 나눈 뒤
        순서를 섞어 수신기에 넣고, SHA-256으로 확인해 다시 조립했습니다.
        실제 전송은 다른 기기의 카메라로 확인하세요.
        """
        
        let frames = (try? TransferSessionAssembler.encodePackets(
            fileName: "simulation.txt", data: Data(sampleData.utf8), chunkSize: 60
        ).map { $0.serialize() }) ?? []
        let shuffled = frames.shuffled()
        
        Task {
            for packet in shuffled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                await MainActor.run {
                    receiverVM.processScannedCode(packet)
                }
            }
            await MainActor.run {
                isSimulating = false
            }
        }
    }
}

#Preview {
    ContentView()
}
