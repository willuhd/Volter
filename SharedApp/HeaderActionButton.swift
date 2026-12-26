import SwiftUI

struct HeaderActionButton: View {
    let isApplying: Bool
    let showingSettings: Bool
    let hasPendingChanges: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .frame(width: 20, height: 20)
                    .opacity(isApplying ? 1 : 0)

                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Color(NSColor.controlColor))
                    .clipShape(Circle())
                    .opacity(showingSettings && !isApplying ? 1 : 0)

                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 20, height: 20)
                    .background(Color.blue)
                    .clipShape(Circle())
                    .opacity(!showingSettings && !isApplying && hasPendingChanges ? 1 : 0)

                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(.primary)
                    .frame(width: 20, height: 20)
                    .background(Color(NSColor.controlColor))
                    .clipShape(Circle())
                    .opacity(!showingSettings && !isApplying && !hasPendingChanges ? 1 : 0)
            }
            .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .disabled(isApplying)
        .animation(.easeInOut(duration: 0.2), value: isApplying)
        .animation(.easeInOut(duration: 0.25), value: showingSettings)
        .animation(.easeInOut(duration: 0.2), value: hasPendingChanges)
    }
}
