import AppKit
import Foundation

// MARK: - Restrained macOS Haptic Feedback Engine

/// Restrained AppKit haptic semantics mapped cleanly onto `NSHapticFeedbackManager`.
/// Automatically silences itself when macOS Reduce Motion is active or the user disables haptics.
enum TroveHapticEvent: String, CaseIterable, Hashable, Sendable {
    /// Crossing 100% zoom or column-count step detents.
    case zoomDetent
    /// Rotation snapping to 0°/90°/180°, moodboard guide alignment, or compare split center.
    case snapAlignment
    /// Triage Pick/Reject confirmation or star rating change.
    case cullDecision
    /// Touch ID or system password unlock of a Private Vault.
    case vaultUnlock

    var feedbackPattern: NSHapticFeedbackManager.FeedbackPattern {
        switch self {
        case .zoomDetent:
            return .levelChange
        case .snapAlignment:
            return .alignment
        case .cullDecision, .vaultUnlock:
            return .generic
        }
    }

    var minimumIntervalSeconds: TimeInterval {
        switch self {
        case .zoomDetent:
            return 0.045
        case .snapAlignment:
            return 0.055
        case .cullDecision:
            return 0.040
        case .vaultUnlock:
            return 0.250
        }
    }
}

@MainActor
enum TroveHaptics {
    static let enabledDefaultsKey = "trove.haptics.enabled"

    private static var lastPerformedAt: [TroveHapticEvent: TimeInterval] = [:]

    /// Persisted user preference (defaults to enabled when unset).
    static var isEnabled: Bool {
        get {
            guard UserDefaults.standard.object(forKey: enabledDefaultsKey) != nil else {
                return true
            }
            return UserDefaults.standard.bool(forKey: enabledDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledDefaultsKey)
        }
    }

    /// True only when user preference is enabled AND macOS Reduce Motion is off.
    static var shouldEmit: Bool {
        guard isEnabled else { return false }
        return !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Emits a restrained Force Touch trackpad tap for the given semantic event.
    static func perform(_ event: TroveHapticEvent) {
        guard shouldEmit else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = lastPerformedAt[event], (now - prev) < event.minimumIntervalSeconds {
            return
        }
        lastPerformedAt[event] = now
        NSHapticFeedbackManager.defaultPerformer.perform(
            event.feedbackPattern,
            performanceTime: .now
        )
    }
}
