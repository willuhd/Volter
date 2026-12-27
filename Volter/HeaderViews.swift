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

struct SleepStealthControls: View {
    let disableSleep: Bool
    let stealth: Bool
    let isApplying: Bool
    var labelFont: Font = .body
    var labelGap: CGFloat = 12
    var stealthWidth: CGFloat? = nil
    var stealthLeading: CGFloat = 8
    var pushStealthRight: Bool = false
    let onDisableSleepChange: (Bool) -> Void
    let onStealthToggle: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Toggle(
                "",
                isOn: Binding(
                    get: { disableSleep },
                    set: { onDisableSleepChange($0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .frame(width: 32, height: 18, alignment: .leading)
            .accessibilityLabel("Disable sleep")
            .disabled(isApplying)
            .help("Prevents system sleep, including when the lid is closed")

            Color.clear.frame(width: labelGap, height: 18)

            Text("Disable sleep")
                .font(labelFont)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 18, alignment: .leading)

            if disableSleep {
                if pushStealthRight {
                    Spacer(minLength: stealthLeading)
                }
                Button(action: onStealthToggle) {
                    Text("Stealth")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(stealth ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 18)
                        .background(stealth ? Color.accentColor : Color(NSColor.controlColor))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.leading, pushStealthRight ? 0 : stealthLeading)
                .frame(maxWidth: stealthWidth ?? .infinity)
                .frame(height: 18)
                .disabled(isApplying)
                .help("When enabled, lock the screen as soon as the lid opens")
                .transition(.opacity.combined(with: .scale))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: disableSleep)
    }
}
