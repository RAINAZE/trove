import Combine
import Foundation

/// Decoupled transient Toast, Drop-Shelf, Format Painter, and Similarity Banner store.
/// Held as a `let` constant by `AppState` so high-frequency toast pulses, hover pauses,
/// and shelf edits invalidate only leaf HUD/Toast views instead of broadcasting
/// `AppState.objectWillChange` across the entire workspace tree.
@MainActor
final class ToastHudStore: ObservableObject {
    @Published var toastQueue: [InteractiveToastItem] = []
    @Published var isToastHoverPaused: Bool = false
    @Published var toastMessage: String? = nil

    @Published var showShelf: Bool = false
    @Published var shelfItemIds: [String] = []
    @Published var painterSourceItemIdx: UInt32? = nil
    @Published var activeSimilarityBanner: String? = nil

    var toastTask: Task<Void, Never>? = nil

    func enqueueToast(
        _ message: String,
        severity: ToastSeverity = .info,
        showsUndo: Bool = false,
        viewActionTitle: String? = nil,
        onUndo: (@MainActor () -> Void)? = nil,
        onView: (@MainActor () -> Void)? = nil
    ) {
        let item = InteractiveToastItem(
            message: message,
            severity: severity,
            showsUndo: showsUndo,
            viewActionTitle: viewActionTitle,
            onUndo: onUndo,
            onView: onView
        )
        if let last = toastQueue.last, last.message == message {
            toastQueue.removeLast()
        }
        toastQueue.append(item)
        if toastQueue.count > 4 {
            toastQueue.removeFirst(toastQueue.count - 4)
        }
        toastMessage = message
        scheduleToastDismiss()
    }

    func dismissToast(id: UUID) {
        toastQueue.removeAll { $0.id == id }
        toastMessage = toastQueue.last?.message
        if toastQueue.isEmpty {
            toastTask?.cancel()
            toastTask = nil
        } else if !isToastHoverPaused {
            scheduleToastDismiss()
        }
    }

    func dismissAllToasts() {
        toastTask?.cancel()
        toastTask = nil
        toastQueue.removeAll()
        toastMessage = nil
    }

    func setToastHoverPaused(_ paused: Bool) {
        isToastHoverPaused = paused
        if paused {
            toastTask?.cancel()
            toastTask = nil
        } else if !toastQueue.isEmpty {
            scheduleToastDismiss()
        }
    }

    func scheduleToastDismiss() {
        toastTask?.cancel()
        guard !isToastHoverPaused, let visible = toastQueue.last else { return }
        let targetId = visible.id
        let hasInteractive = visible.showsUndo || visible.onView != nil
        let delayNs: UInt64 = hasInteractive ? 6_000_000_000 : 3_000_000_000
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            guard let self, !self.isToastHoverPaused else { return }
            self.toastQueue.removeAll { $0.id == targetId }
            self.toastMessage = self.toastQueue.last?.message
            if !self.toastQueue.isEmpty {
                self.scheduleToastDismiss()
            }
        }
    }

    func cancelTasks() {
        toastTask?.cancel()
        toastTask = nil
    }
}
