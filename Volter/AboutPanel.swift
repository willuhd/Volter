import SwiftUI
import AppKit

struct AboutPanel: View {
    var variant: String? = nil
    @State private var githubHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Text("Volter")
                .font(.system(size: 16, weight: .bold))
            if let variant {
                Text(variant)
                    .font(.system(size: 11, weight: .light))
                    .foregroundColor(.secondary)
            }
            Text("·")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Button(action: {
                NSWorkspace.shared.open(URL(string: "https://github.com/willuhd/Volter")!)
            }) {
                Text("GitHub")
                    .font(.system(size: 12))
                    .foregroundColor(githubHovered ? .primary : .secondary)
            }
            .buttonStyle(.plain)
            .onHover { githubHovered = $0 }
        }
    }
}
