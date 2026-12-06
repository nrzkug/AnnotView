import Foundation
import Observation

/// Remembers the color last used for each annotation kind.
@MainActor
@Observable
final class AnnotationColorMemory {
    static let shared = AnnotationColorMemory()

    private(set) var revision = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func color(for kind: Annotation.Kind) -> Annotation.Color {
        guard let stored = defaults.string(forKey: "annotationColor.\(kind.rawValue)") else {
            return Self.initialDefault(for: kind)
        }
        let p = stored.split(separator: ",").compactMap { Double($0) }
        guard p.count == 4 else { return Self.initialDefault(for: kind) }
        return Annotation.Color(red: p[0], green: p[1], blue: p[2], alpha: p[3])
    }

    func set(_ c: Annotation.Color, for kind: Annotation.Kind) {
        defaults.set("\(c.red),\(c.green),\(c.blue),\(c.alpha)", forKey: "annotationColor.\(kind.rawValue)")
        revision += 1
    }

    private static func initialDefault(for kind: Annotation.Kind) -> Annotation.Color {
        switch kind {
        case .highlight: .init(red: 1, green: 0.819611, blue: 0, alpha: 0.4)
        case .underline: .init(red: 0.243, green: 0.725, blue: 0.353, alpha: 1)
        case .strikeout, .ink: .init(red: 0.972549, green: 0.392151, blue: 0.392151, alpha: 1)
        case .note: .init(red: 0.588242, green: 0.262741, blue: 0.988235, alpha: 1)
        case .caret: .init(red: 0.752945, green: 0.215683, blue: 0.768631, alpha: 1)
        }
    }
}
