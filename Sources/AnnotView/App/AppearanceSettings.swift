import AppKit
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
@Observable
final class AppearanceSettings {
    var appearance: AppAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: key)
            if appliesToApplication {
                applyToApplication()
            }
        }
    }

    var defaultAuthorName: String {
        didSet { defaults.set(defaultAuthorName, forKey: authorKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let authorKey: String
    @ObservationIgnored private let appliesToApplication: Bool

    init(
        defaults: UserDefaults = .standard,
        key: String = "appearance",
        authorKey: String = "defaultAuthorName",
        appliesToApplication: Bool? = nil
    ) {
        self.defaults = defaults
        self.key = key
        self.authorKey = authorKey
        self.appliesToApplication = appliesToApplication ?? (defaults === UserDefaults.standard)
        appearance = AppAppearance(rawValue: defaults.string(forKey: key) ?? "") ?? .system
        defaultAuthorName = defaults.string(forKey: authorKey) ?? ""
        if self.appliesToApplication {
            applyToApplication()
        }
    }

    func applyToApplication() {
        NSApp?.appearance = appearance.nsAppearance
    }
}
