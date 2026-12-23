import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// What `ScreenKeeper` changes on the device.
@MainActor
public protocol ScreenControlling: AnyObject {
    /// 0...1, or `nil` where an app cannot set it (macOS).
    var brightness: Double? { get set }
    var staysAwake: Bool { get set }
}

/// Keeps the screen on, and bright while it shows codes, and puts both back afterwards.
@MainActor
public final class ScreenKeeper {
    public static let shared = ScreenKeeper(screen: SystemScreen())

    private let screen: ScreenControlling
    private var requests: [String: Bool] = [:]
    private var originalAwake: Bool?
    private var original: Double?
    private var applied: Double?

    public init(screen: ScreenControlling) {
        self.screen = screen
    }

    /// `owner` needs the screen on, and at full brightness if `bright`.
    public func begin(_ owner: String, bright: Bool) {
        requests[owner] = bright
        update()
    }

    public func end(_ owner: String) {
        requests[owner] = nil
        update()
    }

    private func update() {
        if requests.isEmpty {
            if let originalAwake { screen.staysAwake = originalAwake }
            originalAwake = nil
        } else if originalAwake == nil {
            originalAwake = screen.staysAwake
            screen.staysAwake = true
        }

        if requests.values.contains(true) {
            guard original == nil, let current = screen.brightness else { return }
            original = current
            screen.brightness = 1
            applied = screen.brightness
        } else if let original {
            // If the user moved the slider meanwhile, that is the wanted brightness now.
            if let applied, let current = screen.brightness, abs(current - applied) < 0.02 {
                screen.brightness = original
            }
            self.original = nil
            self.applied = nil
        }
    }
}

/// The real screen.
@MainActor
final class SystemScreen: ScreenControlling {
    #if os(iOS)
    private var device: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }
    var brightness: Double? {
        get { device.map { Double($0.brightness) } }
        set { if let newValue { device?.brightness = CGFloat(newValue) } }
    }
    var staysAwake: Bool {
        get { UIApplication.shared.isIdleTimerDisabled }
        set { UIApplication.shared.isIdleTimerDisabled = newValue }
    }
    #else
    private var activity: NSObjectProtocol?
    var brightness: Double? {
        get { nil }
        set {}
    }
    var staysAwake: Bool {
        get { activity != nil }
        set {
            if newValue, activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .userInitiated], reason: "QR transfer")
            } else if !newValue, let current = activity {
                ProcessInfo.processInfo.endActivity(current)
                activity = nil
            }
        }
    }
    #endif
}
