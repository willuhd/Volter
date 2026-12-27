import SwiftUI
import AppKit

struct AboutPanel: View {
    var variant: String? = nil
    @State private var githubHovered = false

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 4) {
            Text("Volter")
                .font(.system(size: 16, weight: .bold))
            if let variant {
                Text(variant)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(.secondary)
            }
            Text("·")
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.secondary)
            Button(action: {
                NSWorkspace.shared.open(URL(string: "https://github.com/willuhd/Volter")!)
            }) {
                Text("GitHub")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(githubHovered ? .primary : .secondary)
            }
            .buttonStyle(.plain)
            .onHover { githubHovered = $0 }
        }
    }
}

struct SettingsQuitButton: View {
    var body: some View {
        Button(action: {
            NSApp.terminate(nil)
        }) {
            Text("Quit")
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.red)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Color(NSColor.controlColor))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
