import SwiftUI
import AppKit

struct SettingsQuitButton: View {
    var body: some View {
        Button(action: {
            NSApp.terminate(nil)
        }) {
            Text("Quit Volter")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.red)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(Color(NSColor.controlColor))
                .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }
}
