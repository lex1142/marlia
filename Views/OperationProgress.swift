import Foundation
import SwiftUI

/// A file operation shown in the HUD. Copy/move/duplicate/trash/delete send an
/// OperationSnapshot (files and bytes, see OperationReporter). Archive extraction only has a
/// "done of N" counter, known once the archive's listing is read; archive creation and user
/// commands have no total at all, so it's just a spinner (total == 0).
@MainActor
final class OperationProgress: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    @Published var completed = 0
    @Published var total = 0
    @Published private(set) var snapshot: OperationSnapshot?
    /// Speed and time left, refreshed once a second: ten times a second they'd be unreadable.
    @Published private(set) var bytesPerSecond: Double?
    @Published private(set) var secondsLeft: TimeInterval?
    @Published private(set) var isPaused = false
    @Published private(set) var isCancelled = false
    let startedAt = Date()
    /// false for steps that must not stop halfway (a two-phase batch rename, installing an
    /// app): the row then has no Pause/Cancel, and quitting waits for them.
    let isInterruptible: Bool

    private var rate = OperationRate()
    private var rateShownAt: TimeInterval = 0

    /// The actual pause/cancel lives in OperationControl.swift. The @Published fields above
    /// merely mirror its state for the HUD; blocking/stopping the work happens there.
    let control: OperationControl

    init(title: String, snapshot: OperationSnapshot? = nil, control: OperationControl = OperationControl(), isInterruptible: Bool = true) {
        self.control = control
        self.isInterruptible = isInterruptible
        self.title = title
        self.snapshot = snapshot
    }

    var isIndeterminate: Bool {
        if let snapshot {
            return snapshot.phase == .waiting || snapshot.phase == .preparing || snapshot.workTotal <= 0
        }
        return total <= 0
    }

    var fractionCompleted: Double {
        if let snapshot { return snapshot.fraction }
        guard total > 0 else { return 0 }
        return min(1, Double(completed) / Double(total))
    }

    func apply(_ new: OperationSnapshot) {
        // Each snapshot arrives in a task of its own, and their order isn't guaranteed.
        guard new.time >= (snapshot?.time ?? 0) else { return }
        snapshot = new
        guard new.phase == .running, !isPaused else { return }
        rate.add(new)
        guard new.time - rateShownAt >= 1 else { return }
        rateShownAt = new.time
        bytesPerSecond = rate.bytesPerSecond
        secondsLeft = rate.secondsLeft(new)
    }

    func togglePause() {
        if isPaused {
            control.resume()
        } else {
            control.pause()
        }
        isPaused.toggle()
        rate.reset()
        bytesPerSecond = nil
        secondsLeft = nil
    }

    func cancel() {
        control.cancel()
        isCancelled = true
    }
}

/// The HUD in the window corner: every running operation, in every window. A view of its own,
/// so that the list changing doesn't re-render the panes (see PanesRootView).
struct OperationsOverlay: View {
    @ObservedObject private var center = OperationCenter.shared

    var body: some View {
        if !center.visible.isEmpty {
            VStack(alignment: .trailing, spacing: 8) {
                ForEach(center.visible) { OperationProgressRow(op: $0) }
            }
            .padding(14)
        }
    }
}

/// One row of the HUD overlay: the title, a progress bar (or a spinner while the total is
/// unknown) and, where the operation reports them, sizes, files, speed and time left.
struct OperationProgressRow: View {
    @ObservedObject var op: OperationProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(op.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(op.title)

                Spacer(minLength: 4)

                if op.isInterruptible {
                    Button {
                        op.togglePause()
                    } label: {
                        Image(systemName: op.isPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.plain)
                    .help(op.isPaused ? "Resume" : "Pause")
                    .accessibilityLabel(op.isPaused ? "Resume" : "Pause")

                    Button {
                        op.cancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .help("Cancel")
                    .accessibilityLabel("Cancel")
                }
            }
            .foregroundStyle(.primary)
            .disabled(op.isCancelled)

            if op.isIndeterminate {
                // A bar rather than a spinner when a real bar is about to take its place.
                if op.snapshot != nil {
                    ProgressView().progressViewStyle(.linear)
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                ProgressView(value: op.fractionCompleted)
            }

            if let snapshot = op.snapshot {
                details(snapshot)
            } else {
                if !op.isIndeterminate { line("\(op.completed) of \(op.total)", status) }
                else if let status { line(status, nil) }
            }
        }
        .padding(10)
        .frame(width: 300, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .shadow(radius: 2)
        .opacity(op.isCancelled ? 0.5 : 1)
    }

    /// What replaces the time estimate when there is something more important to say.
    private var status: String? {
        if op.isCancelled { return "Cancelling…" }
        if op.isPaused { return "Paused" }
        return nil
    }

    @ViewBuilder
    private func details(_ snapshot: OperationSnapshot) -> some View {
        switch snapshot.phase {
        case .waiting:
            line(status ?? "Waiting for other operations…", nil)
        case .preparing:
            line(status ?? "Preparing…", snapshot.filesTotal > 0 ? totals(snapshot) : nil)
        case .running, .removingOriginals:
            // 100% only when it's really over.
            let percent = snapshot.fraction >= 1 ? "100%" : "\(min(99, Int((snapshot.fraction * 100).rounded())))%"
            let files = "\(min(snapshot.filesDone, snapshot.filesTotal).formatted()) of \(count(snapshot.filesTotal))"
            let timeLeft = status ?? op.secondsLeft.map(OperationRate.describe(secondsLeft:))
            if snapshot.bytesTotal > 0 {
                line("\(size(min(snapshot.bytesDone, snapshot.bytesTotal))) of \(size(snapshot.bytesTotal)) (\(percent))",
                     op.bytesPerSecond.map { size(Int64($0)) + "/s" })
                // "0 of 1 file" says nothing.
                line(snapshot.filesTotal > 1 ? files : "", timeLeft)
            } else {
                line("\(files) (\(percent))", timeLeft)
            }
            // A single file is already named in the title.
            if snapshot.phase == .removingOriginals {
                line("Removing the originals…", nil)
            } else if snapshot.filesTotal > 1 {
                line(snapshot.currentName.isEmpty ? " " : snapshot.currentName, nil)
            }
        }
    }

    private func line(_ leading: String, _ trailing: String?) -> some View {
        HStack(spacing: 8) {
            Text(leading)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let trailing {
                Text(trailing).layoutPriority(1)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private func totals(_ snapshot: OperationSnapshot) -> String {
        snapshot.bytesTotal > 0 ? "\(count(snapshot.filesTotal)), \(size(snapshot.bytesTotal))" : count(snapshot.filesTotal)
    }

    private func count(_ files: Int) -> String { "\(files.formatted()) \(files == 1 ? "file" : "files")" }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
