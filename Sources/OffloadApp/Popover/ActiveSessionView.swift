import SwiftUI

struct ActiveSessionView: View {
    @Environment(AppState.self) private var app
    var vm: SessionViewModel

    private var isPaused: Bool {
        vm.phase == .pausedByUser || vm.phase == .pausedCardGone
    }

    private var isFinishingCard: Bool { vm.phase == .wiping || vm.phase == .ejecting }

    private var cardProgress: Double {
        if vm.phase == .wiping { return vm.erasureProgress?.fraction ?? 0 }
        if vm.phase == .ejecting { return 1 }
        if vm.isClearingAfterFailedTransfer { return vm.verification?.fraction ?? 0 }
        if vm.isChecking { return vm.verification?.fraction ?? 0 }
        return min(0.99, vm.overallFraction)
    }

    var body: some View {
        VStack(spacing: 12) {
            header

            HStack(spacing: 18) {
                CardProgressView(progress: cardProgress)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(vm.headlinePercent)%")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text(statusWord)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // Reserve room for the longest status so changing words or
                // percentage digits cannot recenter the card and headline.
                .frame(width: 164, alignment: .leading)
            }
            .padding(.top, 2)

            if isFinishingCard {
                if vm.phase == .wiping {
                    VStack(alignment: .leading, spacing: 6) {
                        if let progress = vm.erasureProgress {
                            ProgressTrack(fraction: progress.fraction, tint: Theme.accent)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Card erasure progress")
                                .accessibilityValue("\(vm.headlinePercent) percent")
                        } else {
                            ProgressView().tint(Theme.accent)
                                .accessibilityLabel("Preparing to erase the card")
                        }
                        if let detail = vm.erasureDetail {
                            Text(detail).font(.system(size: 12, weight: .medium)).monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 16)
                }
            } else if vm.isClearingAfterFailedTransfer {
                VStack(spacing: 6) {
                    if let verification = vm.verification, verification.filesTotal > 0 {
                        ProgressView(value: verification.fraction)
                        Text("\(verification.filesDone) / \(verification.filesTotal) files checked")
                            .font(.system(size: 11))
                            .monospacedDigit()
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button("Cancel Check") { app.cancelTapped() }
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
            } else {
                transferDetails
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var transferDetails: some View {
        VStack(spacing: 12) {
            VStack(spacing: 2) {
                if vm.phase == .pausedCardGone {
                    Text("Card removed — re-insert to finish")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.orange)
                } else if vm.isChecking {
                    etaLine("Check remaining", Fmt.eta(vm.verification?.eta))
                    Text("Your card is kept until every safety check passes")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                } else {
                    etaLine("Card free in", vm.etaCardFreeText)
                    etaLine("All on NAS in", vm.etaAllSafeText)
                }
            }

            VStack(spacing: 6) {
                StageProgressRow(label: "CARD → MAC", fraction: vm.hop1Fraction,
                                 speedText: vm.isChecking ? "Copied" : vm.hop1SpeedText, tint: Theme.accent)
                StageProgressRow(label: "MAC → NAS", fraction: vm.hop2Fraction,
                                 speedText: vm.isChecking ? "Copied" : vm.hop2SpeedText, tint: Theme.safe)
            }
            .padding(.horizontal, 16)

            if let detail = vm.nasActivityDetail {
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.orange)
                    .padding(.horizontal, 16)
                    .accessibilityLabel(detail)
            }

            if let v = vm.verification {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(v.label).fontWeight(.semibold)
                        Spacer()
                        Text(Fmt.speed(v.bytesPerSecond)).monospacedDigit()
                    }
                    ProgressView(value: v.fraction).tint(Theme.safe)
                    Text("\(v.filesDone) / \(v.filesTotal) files verified · \(Fmt.bytes(v.bytesDone)) / \(Fmt.bytes(v.bytesTotal)) read")
                        .monospacedDigit()
                    if let detail = vm.verificationDetail {
                        Text(detail).foregroundStyle(v.secondsWithoutProgress >= 10 && v.activeFiles > 0 ? .orange : .secondary)
                            .lineLimit(2)
                    }
                }
                .font(.system(size: 10.5))
                .padding(.horizontal, 16)
                .accessibilityElement(children: .combine)
            }

            if vm.samples.count >= 2 && !vm.isChecking {
                ThroughputSparkline(samples: vm.samples)
                    .frame(height: 56)
                    .padding(.horizontal, 16)
            }

            VStack(spacing: 1) {
                if !vm.isChecking && !vm.filesText.isEmpty {
                    Text("\(vm.filesText) · \(vm.bytesText)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if !vm.isChecking, let name = vm.currentFileName {
                    Text(name)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(height: 26)
        }
    }

    private var header: some View {
        HStack {
            Text(vm.cardTitle)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            if vm.resumed {
                Text("RECOVERED")
                    .font(.system(size: 8, weight: .bold))
                    .padding(.horizontal, 4).padding(.vertical, 1.5)
                    .background(Theme.accent.opacity(0.2), in: Capsule())
                    .help("Continuing saved progress from an unfinished transfer. Completed work is checked before continuing.")
                    .accessibilityLabel("Recovered progress from an unfinished transfer")
            }
            Spacer()
            if vm.phase == .transferring || isPaused {
                Button {
                    isPaused ? app.resumeTapped() : app.pauseTapped()
                } label: {
                    Image(systemName: isPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.borderless)
                .help(isPaused ? "Resume" : "Pause")
                .accessibilityLabel(isPaused ? "Resume offload" : "Pause offload")
                Button {
                    app.cancelTapped()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Cancel — nothing is deleted")
                .accessibilityLabel("Cancel offload — nothing is deleted")
            }
            if vm.phase == .verifyingDestination, !vm.isClearingAfterFailedTransfer {
                Button { app.cancelTapped() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Stop checking — keep the card unchanged")
                    .accessibilityLabel("Stop verification — keep card")
            }
        }
        .padding(.horizontal, 16)
    }

    private var statusWord: String {
        switch vm.phase {
        case .scanning: "scanning card"
        case .waitingForNAS: "waiting for NAS"
        case .pausedByUser: "paused"
        case .pausedCardGone: "card removed"
        case .wiping: "Erasing card"
        case .ejecting: "Ejecting card"
        case .verifyingDestination where vm.isClearingAfterFailedTransfer: vm.verification?.label ?? "Checking card files"
        default:
            // Name the phase the user is actually in. The card read (hop1)
            // finishes well before the NAS upload (hop2); once it's done the
            // work is uploading, then verifying — never "complete" mid-transfer.
            vm.transferStatus
        }
    }

    private func etaLine(_ label: String, _ value: String?) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .frame(width: 116, alignment: .trailing)
            Text(value ?? "estimating…")
                .monospacedDigit()
                .foregroundStyle(value == nil ? .secondary : .primary)
                // Keep the label/value boundary fixed as estimates change.
                .frame(width: 104, alignment: .leading)
        }
        .font(.system(size: 14, weight: .semibold))
        .lineLimit(1)
    }
}
