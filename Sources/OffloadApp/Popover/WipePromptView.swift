import SwiftUI

/// Countdown mode (auto policies) or explicit consent (ask-each-time policy).
struct WipePromptView: View {
    @Environment(AppState.self) private var app
    var vm: SessionViewModel

    var body: some View {
        VStack(spacing: 12) {
            if vm.phase == .wipeCountdown, let seconds = vm.wipeCountdown {
                Label {
                    Text("Wiping \(vm.card.volumeName) in \(seconds)s")
                        .monospacedDigit()
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .font(.system(size: 17, weight: .semibold))
                .accessibilityLabel("Wiping \(vm.card.volumeName) in \(seconds) seconds")

                subtitle

                HStack(spacing: 8) {
                    Button {
                        app.cancelWipeTapped()
                    } label: {
                        Text("Cancel wipe").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Cancel wipe — keep the card's contents")

                    Button(role: .destructive) {
                        app.confirmWipeNowTapped(sessionID: vm.sessionID)
                    } label: {
                        Text("Wipe Now").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .help("Run the final backup checks now, then permanently erase the transfer files from this card.")
                }
                .padding(.horizontal, 30)
            } else {
                Text("Wipe \(vm.card.volumeName)?")
                    .font(.system(size: 17, weight: .semibold))

                subtitle

                HStack(spacing: 8) {
                    Button {
                        app.confirmWipeTapped()
                    } label: {
                        Text("Wipe Card").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.safe)

                    Button {
                        app.cancelWipeTapped()
                    } label: {
                        Text("Keep contents").frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 30)
            }
        }
        .padding(.vertical, 22)
    }

    private var subtitle: some View {
        Text("After checking backups, SD Offload will permanently erase the \(vm.plannedFiles) transfer files from this card.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
    }
}
