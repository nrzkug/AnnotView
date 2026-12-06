import Foundation
import Observation
import Sparkle

@MainActor
@Observable
final class AppUpdater {
    private(set) var canCheckForUpdates = false
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    var diagnosticStatus: String {
        controller == nil ? "Unavailable (requires a configured app bundle)"
            : (canCheckForUpdates ? "Ready" : "Not ready or busy")
    }

    init(bundle: Bundle = .main) {
        guard Self.isConfigured(bundleURL: bundle.bundleURL, feedURL: bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String) else {
            controller = nil; return
        }
        let ctrl = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        controller = ctrl
        canCheckObservation = ctrl.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            let canCheck = change.newValue ?? false
            Task { @MainActor [weak self] in self?.canCheckForUpdates = canCheck }
        }
    }

    static func isConfigured(bundleURL: URL, feedURL: String?) -> Bool {
        bundleURL.pathExtension == "app"
            && feedURL.flatMap(URL.init(string:)).map { $0.scheme?.lowercased() == "https" && !($0.host ?? "").isEmpty } == true
    }

    func start() { guard !started, let controller else { return }; started = true; controller.startUpdater() }
    func checkForUpdates() { if canCheckForUpdates { controller?.checkForUpdates(nil) } }
}
