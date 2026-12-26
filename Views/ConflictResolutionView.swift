import AppKit
import SwiftUI

/// The user's answer in the name-conflict dialog.
enum ConflictChoice: Equatable {
    case skip, replace, keepBoth
    /// Replace only if the incoming file is newer, otherwise keep what's there.
    case replaceIfNewer
    case merge(MergePolicy)
    /// Don't copy/move anything at all.
    case cancel
}

extension MergePolicy {
    var title: String {
        switch self {
        case .keepNewer: return "Keep the newer one"
        case .replace: return "Replace"
        case .keepExisting: return "Keep the existing one"
        }
    }
}

/// Name-conflict dialog for copy/move: both items side by side, so the choice doesn't have to
/// be made blind. "Apply to all" covers the remaining conflicts of the same kind — an answer
/// given for a file never decides about a whole folder.
struct ConflictResolutionView: View {
    let conflict: PendingConflict
    let onResolve: (ConflictChoice, Bool) -> Void

    @State private var applyToAll = false
    @State private var policy: MergePolicy = .keepNewer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("“\(conflict.item.name)” already exists in “\(conflict.destination.lastPathComponent)”")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                side(conflict.existing, title: "Already there", isNewer: newer == .existing)
                side(conflict.item, title: conflict.mode == .copy ? "Being copied" : "Being moved", isNewer: newer == .incoming)
            }

            if conflict.canMerge {
                Picker("Files that exist in both folders:", selection: $policy) {
                    ForEach(MergePolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .fixedSize()
            }

            if conflict.remaining > 0 {
                Toggle(applyTitle, isOn: $applyToAll)
            }

            HStack {
                Button("Cancel") { onResolve(.cancel, false) }
                    .keyboardShortcut(.cancelAction)
                    .help(conflict.mode == .copy ? "Copy nothing" : "Move nothing")
                Spacer()
                Button("Skip") { onResolve(.skip, applyToAll) }
                Button("Replace", role: .destructive) { onResolve(.replace, applyToAll) }
                    .help("The existing item goes to the Trash")
                // Useful for many files at once; for a single one the dates above answer it.
                if !conflict.canMerge, conflict.remaining > 0 {
                    Button("Replace If Newer") { onResolve(.replaceIfNewer, applyToAll) }
                }
                if conflict.canMerge {
                    Button("Merge") { onResolve(.merge(policy), applyToAll) }
                        .help("Combine both folders; replaced files go to the Trash")
                }
                // The default button (Enter) is the safe "Keep Both", not replacing
                // the existing file: a destructive action must not fire from a stray
                // Enter.
                Button("Keep Both") { onResolve(.keepBoth, applyToAll) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private var applyTitle: String {
        let kind = conflict.canMerge ? (conflict.remaining == 1 ? "folder" : "folders") : (conflict.remaining == 1 ? "item" : "items")
        return "Do the same for \(conflict.remaining) more \(kind)"
    }

    private enum Side { case existing, incoming }

    /// nil when the dates are equal, or meaningless (a folder's date isn't its contents').
    private var newer: Side? {
        guard let existing = conflict.existing, !conflict.canMerge else { return nil }
        let difference = conflict.item.modified.timeIntervalSince(existing.modified)
        guard abs(difference) > FileOperationService.dateTolerance else { return nil }
        return difference > 0 ? .incoming : .existing
    }

    @ViewBuilder
    private func side(_ item: FileItem?, title: String, isNewer: Bool) -> some View {
        HStack(spacing: 10) {
            if let item {
                Image(nsImage: item.icon)
                    .resizable()
                    .frame(width: 32, height: 32)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(details(item))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if isNewer {
                Text("Newer").font(.callout.weight(.medium))
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    private func details(_ item: FileItem?) -> String {
        guard let item else { return "No details available" }
        let date = item.modified == .distantPast ? "unknown date" : item.modified.formatted(date: .abbreviated, time: .standard)
        return item.isNavigableFolder ? "Folder, modified \(date)" : "\(item.displaySize), modified \(date)"
    }
}
