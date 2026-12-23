import SwiftUI

/// Holds a `ScreenKeeper` request while the view is visible and `active`.
private struct KeepsScreenOn: ViewModifier {
    let owner: String
    let active: Bool
    let bright: Bool
    @Environment(\.scenePhase) private var phase

    private var wanted: Bool {
        #if os(iOS)
        // Brightness is a setting of the whole phone: give it back as soon as the app is not in front.
        return active && phase == .active
        #else
        return active && phase != .background
        #endif
    }

    func body(content: Content) -> some View {
        content
            .onAppear { apply(wanted) }
            .onChange(of: wanted) { _, wanted in apply(wanted) }
            .onDisappear { apply(false) }
    }

    private func apply(_ wanted: Bool) {
        if wanted {
            ScreenKeeper.shared.begin(owner, bright: bright)
        } else {
            ScreenKeeper.shared.end(owner)
        }
    }
}

extension View {
    func keepsScreenOn(_ owner: String, while active: Bool, bright: Bool = false) -> some View {
        modifier(KeepsScreenOn(owner: owner, active: active, bright: bright))
    }
}
