import SwiftUI

struct UpdatesSettingsView: View {
    @ObservedObject var updates: Updates

    private func description(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            Form {
                Section("Updates") {
                    Toggle(isOn: $updates.automaticChecks) {
                        description("Check for updates automatically", "Look for a new version once a day.")
                    }
                    Toggle(isOn: $updates.automaticDownloads) {
                        description("Install updates automatically", "Download a new version and install it when Bookmarker quits.")
                    }
                    .disabled(!updates.allowsAutomaticDownloads)
                    Picker(selection: $updates.channel) {
                        Text("Stable").tag(Updates.Channel.stable)
                        Text("Beta").tag(Updates.Channel.beta)
                    } label: {
                        description("Update channel", "Beta builds can have bugs. Switching to Stable does not downgrade the app.")
                    }
                    .pickerStyle(.segmented)
                    Button("Check for Updates…") { updates.check() }
                        .disabled(!updates.canCheck)
                }
                .frame(minWidth: max(0, geometry.size.width - 60), alignment: .leading)
            }
            .formStyle(.grouped)
        }
    }
}
