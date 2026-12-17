import AppKit
import QuartzCore
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    var label: String { rawValue.capitalized }
    var colorScheme: ColorScheme? { self == .system ? nil : (self == .light ? .light : .dark) }
    var nsAppearance: NSAppearance? { self == .system ? nil : NSAppearance(named: self == .light ? .aqua : .darkAqua) }
}

@MainActor
@Observable
final class AppearanceSettings {
    var appearance: AppAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: key)
            if appliesToApplication { applyToApplication(animated: oldValue != appearance) }
        }
    }

    var defaultAuthorName: String {
        didSet { defaults.set(defaultAuthorName, forKey: authorKey) }
    }

    /// When enabled, a PDF changed by another app (e.g. a LaTeX build) is reloaded without asking.
    var autoReloadChangedFiles: Bool {
        didSet { defaults.set(autoReloadChangedFiles, forKey: autoReloadKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let authorKey: String
    @ObservationIgnored private let autoReloadKey: String
    @ObservationIgnored private let appliesToApplication: Bool

    init(defaults: UserDefaults = .standard, key: String = "appearance", authorKey: String = "defaultAuthorName",
         autoReloadKey: String = PDFDocumentManager.autoReloadDefaultsKey, appliesToApplication: Bool? = nil) {
        self.defaults = defaults; self.key = key; self.authorKey = authorKey; self.autoReloadKey = autoReloadKey
        self.appliesToApplication = appliesToApplication ?? (defaults === UserDefaults.standard)
        appearance = AppAppearance(rawValue: defaults.string(forKey: key) ?? "") ?? .system
        defaultAuthorName = defaults.string(forKey: authorKey) ?? ""
        autoReloadChangedFiles = defaults.bool(forKey: autoReloadKey)
        if self.appliesToApplication { applyToApplication(animated: false) }
    }

    func applyToApplication(animated: Bool = false) {
        guard let app = NSApp else { return }
        if animated && !ReaderMotion.systemReduceMotion {
            for window in app.windows where window.isVisible {
                guard let frameView = window.contentView?.superview else { continue }
                frameView.wantsLayer = true
                let t = CATransition()
                t.type = .fade
                t.duration = ReaderMotion.normal
                t.timingFunction = ReaderMotion.easeOutTimingFunction()
                frameView.layer?.add(t, forKey: "annotview.themeTransition")
            }
        }
        app.appearance = appearance.nsAppearance
    }
}
