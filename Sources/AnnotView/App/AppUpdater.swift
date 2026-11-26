import Observation
import Combine
import Foundation
import Sparkle

@MainActor
@Observable
final class AppUpdater {
    private(set) var canCheckForUpdates = false
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var canCheckObservation: AnyCancellable?

    var diagnosticStatus: String {
        controller == nil ? "Unavailable (requires a configured app bundle)"
            : (canCheckForUpdates ? "Ready" : "Not ready or busy")
    }

    init(bundle: Bundle = .main) {
        guard Self.isConfigured(
            bundleURL: bundle.bundleURL,
            feedURL: bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        ) else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
        )
        self.controller = controller
        // Sparkle publishes KVO changes on the main thread.
        canCheckObservation = controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                MainActor.assumeIsolated {
                    self?.canCheckForUpdates = canCheck
                }
            }
    }

    static func isConfigured(bundleURL: URL, feedURL: String?) -> Bool {
        guard bundleURL.pathExtension == "app",
              let feedURL, let url = URL(string: feedURL),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    func start() {
        guard !started, let controller else { return }
        started = true
        controller.startUpdater()
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        controller?.checkForUpdates(nil)
    }
}
