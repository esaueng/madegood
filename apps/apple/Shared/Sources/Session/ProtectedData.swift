#if os(iOS)
    import UIKit

    /// Waits until the iPhone's protected files can be read: after a restart, not before the
    /// first unlock. The app can be launched before that.
    @MainActor
    final class ProtectedData {
        private let isAvailable: () -> Bool
        private let center: NotificationCenter
        private var waiting: CheckedContinuation<Void, Never>?

        init(
            isAvailable: @escaping () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
            center: NotificationCenter = .default
        ) {
            self.isAvailable = isAvailable
            self.center = center
        }

        /// Returns at once when the files can be read already. Not to be called while the app is
        /// still launching (`App.init`), when there is no `UIApplication`: from a task there. One
        /// caller at a time.
        func waitUntilAvailable() async {
            guard !isAvailable() else { return }
            let observers = [
                center.addObserver(
                    forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.resume() } },
                // In case that one came while the app was suspended.
                center.addObserver(
                    forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.resumeIfAvailable() } },
            ]
            // Checked, observed and suspended in one step on the main actor, where both are
            // posted, so an unlock in between is not missed.
            await withCheckedContinuation { waiting = $0 }
            for observer in observers { center.removeObserver(observer) }
        }

        private func resumeIfAvailable() { if isAvailable() { resume() } }

        private func resume() {
            waiting?.resume()
            waiting = nil
        }
    }
#endif
