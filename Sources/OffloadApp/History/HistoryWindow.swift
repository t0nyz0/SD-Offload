import SwiftUI
import Charts
import OffloadCore

struct HistoryWindow: View {
    @Environment(AppState.self) private var app
    @State private var sessions: [SessionRecord] = []
    @State private var selection: UUID?

    var body: some View {
        NavigationSplitView {
            ScrollViewReader { proxy in
                List(sessions, selection: $selection) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Image(systemName: record.state == .done ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .foregroundStyle(record.state == .done ? Theme.safe : .orange)
                                .font(.system(size: 10))
                            Text(record.cardVolumeName)
                                .font(.system(size: 12, weight: .medium))
                        }
                        Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text("\(record.fileCount) file\(record.fileCount == 1 ? "" : "s") · \(Fmt.bytes(record.stats.bytesPlanned))")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                    .tag(record.id)
                }
                .navigationSplitViewColumnWidth(min: 170, ideal: 190)
                .onChange(of: selection) { _, sel in
                    if let sel { withAnimation { proxy.scrollTo(sel, anchor: .center) } }
                }
            }
        } detail: {
            if let record = sessions.first(where: { $0.id == selection }) {
                SessionDetailView(record: record)
            } else {
                ContentUnavailableView("No session selected", systemImage: "sdcard",
                                       description: Text(sessions.isEmpty ? "Offload a card and it shows up here." : "Pick a session on the left."))
            }
        }
        .task {
            sessions = await app.journal.loadHistory(limit: 100)
            selection = app.pendingHistorySelection ?? selection ?? sessions.first?.id
            app.pendingHistorySelection = nil
        }
        // Clicking a recent session in the popover while this window is already open.
        .onChange(of: app.pendingHistorySelection) { _, new in
            if let new { selection = new; app.pendingHistorySelection = nil }
        }
    }
}

struct SessionDetailView: View {
    let record: SessionRecord

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.cardVolumeName)
                        .font(.title2.bold())
                    Text(record.startedAt.formatted(date: .complete, time: .shortened))
                        .foregroundStyle(.secondary)
                    Text(statusLine)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(record.state == .done ? Theme.safe : .orange)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    stat("Recorded NAS verified", "\(record.stats.filesNASVerified + record.stats.filesSkippedDuplicate) of \(record.stats.filesPlanned)")
                    stat("Data", Fmt.bytes(record.stats.bytesPlanned))
                    stat("Duration", record.endedAt.map { Fmt.duration($0.timeIntervalSince(record.startedAt)) } ?? "—")
                    stat("Avg to NAS", Fmt.speed(record.stats.avgNASWriteBps))
                    stat("Avg card read", Fmt.speed(record.stats.avgSDReadBps))
                    stat("Wiped", wipedCount)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Files in this transfer (\(record.files.count))").font(.headline)
                    Text("Results recorded during this transfer. These do not check whether the files are still on the NAS today.")
                        .font(.callout).foregroundStyle(.secondary)
                    if record.files.isEmpty {
                        Text("This history record contains no per-file details.").foregroundStyle(.secondary)
                    }
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(record.files) { file in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(file.fileName).font(.system(size: 13, weight: .semibold))
                                    Spacer()
                                    Text(Fmt.bytes(file.size)).foregroundStyle(.secondary)
                                }
                                Label(file.state.historyResult,
                                      systemImage: file.state.recordsNASVerification ? "checkmark.circle" : "exclamationmark.circle")
                                    .foregroundStyle(file.state.recordsNASVerification ? Theme.safe : .orange)
                                Text("Card: \(file.relPath)")
                                Text("NAS destination: \(file.destRelPath)")
                                DisclosureGroup("Verification details") {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Original SHA-256: \(file.sourceHashHex ?? "Not recorded")")
                                            .font(.system(size: 11, design: .monospaced))
                                        Text("Last recorded update: \(file.stateChangedAt.formatted(date: .abbreviated, time: .standard))")
                                    }
                                }
                                .foregroundStyle(.secondary)
                            }
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                            .padding(.vertical, 10)
                            Divider()
                        }
                    }
                }

                if !record.stats.phases.isEmpty {
                    PhaseTimelineView(phases: record.stats.phases)
                }

                if record.stats.timeline.count >= 2 {
                    Text("Throughput")
                        .font(.headline)
                    Chart {
                        ForEach(Array(record.stats.timeline.enumerated()), id: \.offset) { _, s in
                            LineMark(x: .value("s", s.t), y: .value("MB/s", s.sdReadBps / 1_000_000),
                                     series: .value("series", "Card read"))
                                .foregroundStyle(Theme.accent)
                            LineMark(x: .value("s", s.t), y: .value("MB/s", s.nasWriteBps / 1_000_000),
                                     series: .value("series", "NAS write"))
                                .foregroundStyle(Theme.safe)
                        }
                    }
                    .frame(height: 160)
                }

                if let report = record.wipeReport, !report.blockers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text((report.manuallyClearedAfterSourceLoss == true || report.missingPrimaryPaths != nil && report.ran) ? "Card clear details" : "Why the card wasn't wiped")
                            .font(.headline)
                        ForEach(report.blockers, id: \.self) { blocker in
                            Label(blocker, systemImage: "exclamationmark.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statusLine: String {
        switch record.state {
        case .done:
            // `.done` covers both wipe-ran and user-picked-Keep. Distinguish so the
            // detail doesn't lie to the reader about what happened to the card.
            return record.wipeReport?.ran == true
                ? "Transfer completed — \(record.wipeReport?.filesDeleted ?? 0) files erased from card"
                : "Completed — card kept (contents untouched)"
        case .doneWipeBlocked:
            guard let report = record.wipeReport, report.manuallyClearedAfterSourceLoss == true else {
                return "Card erasure blocked — review file results below"
            }
            guard report.finishedAt != nil else { return "Card clear completion was not recorded" }
            if report.blockers.isEmpty {
                return "Transfer incomplete · \(report.filesDeleted) verified files erased from card"
            }
            return "Erasure stopped · \(report.filesDeleted) files erased from card"
        case .cancelled: return "Transfer cancelled — review recorded file results"
        case .failed: return "Failed — card NOT wiped"
        default: return "In progress"
        }
    }

    private var wipedCount: String {
        guard let report = record.wipeReport, report.ran else { return "no" }
        if report.manuallyClearedAfterSourceLoss == true, report.finishedAt == nil { return "Unknown" }
        return "\(report.filesDeleted) files"
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PhaseTimelineView: View {
    let phases: [PhaseSpan]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Timeline")
                .font(.headline)
                .padding(.bottom, 6)
            ForEach(Array(phases.enumerated()), id: \.offset) { index, phase in
                HStack(alignment: .top, spacing: 8) {
                    VStack(spacing: 0) {
                        Image(systemName: phase.end != nil ? "checkmark.circle.fill" : "circle.dotted")
                            .font(.system(size: 11))
                            .foregroundStyle(phase.end != nil ? Theme.safe : .secondary)
                        if index < phases.count - 1 {
                            Rectangle()
                                .fill(.quaternary)
                                .frame(width: 1, height: 14)
                        }
                    }
                    HStack {
                        Text(phase.name.capitalized)
                            .font(.system(size: 12))
                        Spacer()
                        if let duration = phase.duration {
                            Text(Fmt.duration(duration))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
    }
}
