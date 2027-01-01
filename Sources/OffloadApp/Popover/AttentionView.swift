import SwiftUI
import OffloadEngine

struct AttentionView: View {
    @Environment(AppState.self) private var app
    var vm: SessionViewModel

    var body: some View {
        if let offer = vm.clearCardOffer, vm.phase == .doneWipeBlocked {
            ClearCardConfirmationView(offer: offer)
        } else {
            attention
        }
    }

    private var attention: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.orange)
                .padding(.top, 10)

            Text(vm.failure?.title ?? "Something needs attention")
                .font(.system(size: 15, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            if let detail = vm.failure?.detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            // The reassurance callout — always present when the wipe didn't run.
            if !(vm.failure?.cardWiped ?? false) {
                VStack(spacing: 2) {
                    Text("Your card has NOT been wiped.")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Copied files are also safe in local staging.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 16)
            }

            HStack(spacing: 8) {
                if !vm.cardClearedAfterFailedTransfer {
                    Button {
                        app.retryTapped()
                    } label: {
                        Text(vm.retryButtonTitle).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .help(vm.completed?.canRetryWipe == true
                        ? "Check the saved NAS copies and retry erasure. Photos will not be copied again."
                        : "Retry copying and verifying photos that did not finish transferring.")
                }

                Button("Show staged…") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: app.settings.config.stagingRootPath))
                }
            }
            .padding(.horizontal, 30)

            if vm.completed?.canRetryWipe == true {
                Text("Checks your NAS copies, then retries erasure. No photos are copied again.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 24)
            }
        }
        .padding(.vertical, 14)
    }
}

private struct ClearCardConfirmationView: View {
    @Environment(AppState.self) private var app
    let offer: ClearCardOffer

    var body: some View {
        VStack(spacing: 12) {
            Text("Permanently clear transfer files?")
                .font(.system(size: 17, weight: .semibold))

            VStack(spacing: 3) {
                Text(verbatim: offer.card.volumeName)
                    .font(.system(size: 13, weight: .semibold))
                Text(verbatim: "\(Fmt.bytes(offer.card.capacityBytes)) · \(offer.card.mountPath)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)

            Text(offer.missingPrimaryPaths.isEmpty
                 ? "SD Offload will check the saved copies again, then permanently erase the verified transfer files from this card."
                 : "The listed NAS files are missing. Clearing permanently erases the original copies on this card, including these files. SD Offload will recheck all other required backups.")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)

            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(offer.missingPrimaryPaths.isEmpty ? "Files missing during the transfer" : "Missing NAS files")
                        .font(.system(size: 11, weight: .semibold))
                    Text(offer.missingPrimaryPaths.isEmpty
                         ? "No verified copy was recorded for these files."
                         : "If there is no other copy, these photos will be lost.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(offer.missingPrimaryPaths.isEmpty ? offer.missingPaths : offer.missingPrimaryPaths, id: \.self) { path in
                            Text(verbatim: path)
                                .font(.system(size: 11, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .frame(height: 104)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 8) {
                Button {
                    app.cancelClearCardConfirmation(offerID: offer.id)
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

                Button(role: .destructive) {
                    app.confirmClearCardTapped(offerID: offer.id)
                } label: {
                    Text("Clear Card Anyway").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .onExitCommand { app.cancelClearCardConfirmation(offerID: offer.id) }
    }
}
