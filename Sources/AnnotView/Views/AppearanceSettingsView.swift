import Foundation
import SwiftUI

struct AppearanceSettingsView: View {
    @Bindable var settings: AppearanceSettings

    private var systemAuthorName: String {
        NSFullUserName().trimmedNilIfEmpty ?? NSUserName()
    }

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section {
                TextField("Reviewer Name", text: $settings.defaultAuthorName, prompt: Text(systemAuthorName))
            } header: {
                Text("Annotations")
            } footer: {
                Text("Used as the author name when creating new annotations. Leave empty to use your macOS user name.")
            }
            Section("Documents") {
                Toggle("Reload automatically when the file changes", isOn: $settings.autoReloadChangedFiles)
            }
        }
        .formStyle(.grouped)
        .padding(20)
        .frame(width: 440)
    }
}
