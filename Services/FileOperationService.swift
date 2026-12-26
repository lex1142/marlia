import Foundation
import AppKit

/// Codable: it is stored in the persisted undo history (UndoHistoryStore).
enum TransferMode: Codable { case copy, move }

/// What to do when the destination already has an item with the same name.
/// `merge` is for two folders: their contents are combined, and the policy decides about
/// files that exist in both.
enum ConflictAction: Equatable { case replace, skip, keepBoth, merge(MergePolicy) }

enum MergePolicy: CaseIterable { case keepNewer, replace, keepExisting }

/// Performs copy/move/delete in the background — on the app-wide DiskOperationQueue
/// (see its comment), so concurrent operations from different windows/tabs don't
/// flood the disk with unbounded simultaneous tasks. Operations shown in the HUD take an
/// OperationControl (pause/cancel, effective in the middle of a file: see TreeOperations)
/// and report OperationSnapshots: files and bytes inside the items, not just the items.
final class FileOperationService {

    typealias ProgressHandler = @MainActor (OperationSnapshot) -> Void

    private static func makeReporter(_ control: OperationControl, _ onProgress: @escaping ProgressHandler) -> OperationReporter {
        OperationReporter(control: control) { snapshot in
            Task { @MainActor in onProgress(snapshot) }
        }
    }

    /// Measures every item for which `needsWalk` is true; the others (a rename within a
    /// volume, however big the folder) count as one step each. Returns running totals: entry
    /// i is what must be done once items 0...i are. nil when cancelled.
    private static func measure<Item>(_ items: [Item], url: (Item) -> URL, reporter: OperationReporter, countsBytes: Bool = true,
                                      isSkipped: (Item) -> Bool = { _ in false },
                                      needsWalk: (Item) -> Bool) -> [(files: Int, bytes: Int64)]? {
        reporter.setPhase(.preparing)
        var totals: [(files: Int, bytes: Int64)] = []
        var files = 0
        var bytes: Int64 = 0
        for item in items {
            guard reporter.checkpoint() else { return nil }
            if isSkipped(item) {
                // Nothing to do, nothing to count.
            } else if needsWalk(item) {
                guard let size = TreeOperations.measure(url(item), countsBytes: countsBytes, reporter: reporter) else { return nil }
                files += size.files
                bytes += size.bytes
            } else {
                files += 1
                reporter.addToTotal(files: 1, bytes: 0)
            }
            totals.append((files, bytes))
        }
        reporter.setPhase(.running)
        return totals
    }

    /// One thing to copy or move. Normally one per selected item; merging two folders turns
    /// into one per file or folder that is missing from the destination or replaces something.
    private struct Unit {
        let source: URL
        let target: URL
        /// What to do if `target` exists.
        var onConflict: ConflictAction
        var name: String { source.lastPathComponent }
    }

    /// `modified` dates closer than this count as equal: FAT stores them with 2 s precision.
    static let dateTolerance: TimeInterval = 2

    /// A folder that can be merged (a package such as an .app is treated as a file, a symlink
    /// is a link even if it leads to a folder).
    static func isMergeableFolder(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isPackage != true && values?.isSymbolicLink != true
    }

    static func canMerge(_ source: URL, into target: URL) -> Bool {
        isMergeableFolder(source) && isMergeableFolder(target)
            // One inside the other: the walk would run into what it is changing.
            && !destinationIsWithinSource(target, source: source) && !destinationIsWithinSource(source, source: target)
    }

    /// Plans merging `source` into the existing folder `target`. `folders` collects the source
    /// folders, parents first: after a move the emptied ones are removed.
    private static func planMerge(_ source: URL, into target: URL, policy: MergePolicy,
                                  units: inout [Unit], folders: inout [URL]) throws {
        folders.append(source)
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let existing = target.appendingPathComponent(child.lastPathComponent)
            guard TreeOperations.exists(existing) else {
                units.append(Unit(source: child, target: existing, onConflict: .keepBoth))
                continue
            }
            // Finder's window settings, not the user's data.
            if child.lastPathComponent == ".DS_Store" { continue }
            if isMergeableFolder(child), isMergeableFolder(existing) {
                try planMerge(child, into: existing, policy: policy, units: &units, folders: &folders)
                continue
            }
            let action: ConflictAction
            if isMergeableFolder(child) != isMergeableFolder(existing) {
                action = .keepBoth   // a file against a folder: never lose either
            } else {
                switch policy {
                case .replace: action = .replace
                case .keepExisting: action = .skip
                case .keepNewer: action = modified(child).timeIntervalSince(modified(existing)) > dateTolerance ? .replace : .skip
                }
            }
            units.append(Unit(source: child, target: existing, onConflict: action))
        }
    }

    /// Copies/moves items into destination. `resolutions` holds the decisions for
    /// conflicting names, collected beforehand through the dialog; items without a conflict
    /// or without an entry in resolutions have no conflict — they're transferred as is.
    /// completion receives (from, to) pairs for what was actually transferred — the caller
    /// needs them to be able to undo the operation.
    func transfer(
        items: [FileItem],
        to destination: URL,
        mode: TransferMode,
        resolutions: [FileItem.ID: ConflictAction],
        control: OperationControl = OperationControl(),
        onProgress: @escaping ProgressHandler = { _ in },
        completion: @escaping @MainActor ([(src: URL, dst: URL)]) -> Void
    ) {
        DiskOperationQueue.shared.addOperation {
            var errors: [String] = []
            var performed: [(src: URL, dst: URL)] = []
            let reporter = Self.makeReporter(control, onProgress)
            reporter.setPhase(.preparing)
            var units: [Unit] = []
            var mergedFolders: [URL] = []
            for item in items {
                let target = destination.appendingPathComponent(item.name)
                let action = resolutions[item.id] ?? .keepBoth
                if case .merge(let policy) = action, Self.canMerge(item.url, into: target) {
                    do {
                        try Self.planMerge(item.url, into: target, policy: policy, units: &units, folders: &mergedFolders)
                    } catch {
                        errors.append("\(item.name): \(error.localizedDescription)")
                    }
                } else {
                    units.append(Unit(source: item.url, target: target, onConflict: action))
                }
            }
            // FAT/exFAT and similar: copy without leaving `._name` twins (see PlainCopy).
            let foreignTarget = !PlainCopy.volumeStoresExtendedAttributes(destination)
            let totals = Self.measure(units, url: { $0.source }, reporter: reporter,
                                      isSkipped: { $0.onConflict == .skip },
                                      needsWalk: { mode == .copy || !PlainCopy.sameVolume($0.source, destination) })
            for (index, unit) in units.enumerated() {
                guard let totals, reporter.checkpoint() else { break }
                defer { reporter.settle(files: totals[index].files, bytes: totals[index].bytes) }
                let source = unit.source
                let dst = unit.target
                let folder = dst.deletingLastPathComponent()
                // The target is the item itself — i.e. copying/moving it to where it
                // already is. For a move there's nothing to do, but copying into its own
                // folder is a meaningful "make a copy next to it" (file 2.txt), like ⌘D
                // and like Finder; previously such a paste simply didn't happen, the file
                // was silently skipped. The name is chosen below (uniqueURL); no conflict
                // dialog is needed here: there's nothing to overwrite the original with
                // but itself.
                let isCopyBesideItself = dst == source && mode == .copy
                if dst == source, !isCopyBesideItself { continue }

                // Copying a folder into itself/its own subfolder with a plain copyItem
                // would recurse forever (the fresh copy ends up inside the source and gets
                // copied again…). The copy is made via staging outside the source (below).
                // Moving into itself makes no sense — that's reported as an error.
                let withinSource = Self.destinationIsWithinSource(folder, source: source)
                if withinSource, mode == .move {
                    errors.append("\(unit.name): a folder can’t be moved into itself")
                    continue
                }

                var finalDst = dst
                var replacesExisting = false
                if isCopyBesideItself {
                    finalDst = Self.uniqueURL(for: dst)
                } else if FileManager.default.fileExists(atPath: dst.path) {
                    switch unit.onConflict {
                    case .skip: continue
                    case .replace: replacesExisting = true
                    // .merge gets here only if the folders can't be merged after all.
                    case .keepBoth, .merge: finalDst = Self.uniqueURL(for: dst)
                    }
                }
                let target = finalDst
                // Checked before the work: afterwards a renamed item is no longer there.
                let isRename = mode == .move && PlainCopy.sameVolume(source, destination)
                let perform = {
                    if withinSource {
                        // A single copy: snapshot the source into a temporary folder OUTSIDE
                        // its subtree, then move the snapshot into place — no recursion (see
                        // copyIntoSelf).
                        try Self.copyIntoSelf(source: source, to: target, reporter: reporter)
                    } else if isRename {
                        reporter.startFile(unit.name)
                        try FileManager.default.moveItem(at: source, to: target)
                    } else {
                        // Across volumes a move is a copy plus a delete (below).
                        try Self.copy(source, to: target, foreignTarget: foreignTarget, reporter: reporter)
                    }
                }
                do {
                    if replacesExisting {
                        // To the Trash rather than removeItem: what's being replaced is the
                        // user's existing data, and ⌘Z after a copy only deletes the copy
                        // itself. It comes back if the copy fails or is cancelled.
                        try TreeOperations.replacing(dst, perform)
                    } else {
                        try perform()
                    }
                } catch is CancellationError {
                    break
                } catch {
                    errors.append("\(unit.name): \(error.localizedDescription)")
                    continue
                }
                // Outside `replacing`: by now the copy is complete and stays, whatever
                // happens to the original.
                if mode == .move, !isRename {
                    reporter.setPhase(.removingOriginals)
                    defer { reporter.setPhase(.running) }
                    do {
                        try FileManager.default.removeItem(at: source)
                    } catch {
                        errors.append("\(unit.name): copied, but the original couldn’t be removed. \(error.localizedDescription)")
                        continue
                    }
                }
                performed.append((source, finalDst))
            }
            if mode == .move { mergedFolders.reversed().forEach(Self.removeIfEmptied) }
            reporter.finish()
            control.hadFailures = !errors.isEmpty
            // Snapshot into a let before handing off to a concurrent closure: Swift 5.10
            // rejected capturing a mutable var there. The loop is done, the value no longer
            // changes (see CLAUDE.md).
            let collectedErrors = errors
            let collectedPairs = performed
            Task { @MainActor in
                completion(collectedPairs)
                Self.showErrors(collectedErrors)
            }
        }
    }

    /// Removes a source folder a merge has emptied. rmdir refuses while anything is left
    /// (skipped or failed files), so nothing can be lost here.
    private static func removeIfEmptied(_ folder: URL) {
        let left = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        if left == [".DS_Store"] { unlink(folder.appendingPathComponent(".DS_Store").path) }
        rmdir(folder.path)
    }

    private static func copy(_ source: URL, to destination: URL, foreignTarget: Bool, reporter: OperationReporter) throws {
        let copier = { try TreeOperations.copy($0, to: $1, reporter: reporter) }
        if foreignTarget {
            try PlainCopy.copy(source, to: destination, using: copier)
        } else {
            try copier(source, destination)
        }
    }

    /// Batch rename. Returns (old, new) pairs — the caller needs them for undo.
    func batchRename(_ plan: [(url: URL, newName: String)],
                     completion: @escaping @MainActor ([(from: URL, to: URL)]) -> Void) {
        DiskOperationQueue.shared.addOperation {
            let result = Self.performBatchRename(plan)
            Task { @MainActor in
                completion(result.performed)
                Self.showErrors(result.errors)
            }
        }
    }

    /// The rename runs IN TWO PHASES, and that's not excess caution.
    ///
    /// Selected files may swap names with each other (a→b, b→a) or shift along a chain
    /// (1→2, 2→3). Renaming them one by one in a single pass would overwrite a file the
    /// loop hasn't reached yet — i.e. silently destroy data. So first ALL of them move
    /// to unique temporary names in the same folder, and only then to their targets: by
    /// the second phase no original name is occupied anymore.
    ///
    /// Synchronous and static because it has two callers: the background operation
    /// above and undo (⌘Z), which in this app works with FileManager directly.
    static func performBatchRename(_ plan: [(url: URL, newName: String)])
        -> (performed: [(from: URL, to: URL)], errors: [String]) {
        let manager = FileManager.default
        var staged: [(temp: URL, final: URL, original: URL)] = []
        var performed: [(from: URL, to: URL)] = []
        var errors: [String] = []

        // Phase 1: to temporary names. A failure here leaves the file untouched, so no
        // rollback is needed — just skip it and carry on with the rest.
        for entry in plan {
            guard isValidItemName(entry.newName) else {
                errors.append("\(entry.url.lastPathComponent): \(invalidNameMessage)")
                continue
            }
            let directory = entry.url.deletingLastPathComponent()
            let temporary = directory.appendingPathComponent(".marlia-rename-\(UUID().uuidString)")
            do {
                try manager.moveItem(at: entry.url, to: temporary)
                staged.append((temporary, directory.appendingPathComponent(entry.newName), entry.url))
            } catch {
                errors.append("\(entry.url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        // Phase 2: to target names.
        for entry in staged {
            do {
                try manager.moveItem(at: entry.temp, to: entry.final)
                performed.append((entry.original, entry.final))
            } catch {
                // Leaving the file under its temporary name is not an option under any
                // circumstances — it would simply vanish from the pane (the name starts with
                // a dot). Put it back as it was.
                try? manager.moveItem(at: entry.temp, to: entry.original)
                errors.append("\(entry.original.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return (performed, errors)
    }

    /// Trashing renames the item into the Trash of its volume, so each one is a single step
    /// however big it is.
    func trash(
        items: [FileItem],
        control: OperationControl = OperationControl(),
        onProgress: @escaping ProgressHandler = { _ in },
        completion: @escaping @MainActor ([(original: URL, trashed: URL)], [(item: FileItem, error: Error)]) -> Void
    ) {
        DiskOperationQueue.shared.addOperation {
            var performed: [(original: URL, trashed: URL)] = []
            var failures: [(item: FileItem, error: Error)] = []
            let reporter = Self.makeReporter(control, onProgress)
            let totals = Self.measure(items, url: { $0.url }, reporter: reporter, needsWalk: { _ in false })
            for (index, item) in items.enumerated() {
                guard let totals, reporter.checkpoint() else { break }
                reporter.startFile(item.name)
                var resultingURL: NSURL?
                do {
                    try FileManager.default.trashItem(at: item.url, resultingItemURL: &resultingURL)
                    if let trashed = resultingURL as URL? { performed.append((item.url, trashed)) }
                } catch {
                    failures.append((item, error))
                }
                reporter.settle(files: totals[index].files, bytes: 0)
            }
            reporter.finish()
            control.hadFailures = !failures.isEmpty
            let collectedPairs = performed
            let collectedFailures = failures
            Task { @MainActor in completion(collectedPairs, collectedFailures) }
        }
    }

    /// The volume has no Trash at all (network shares, some flash drives) — as opposed to an
    /// item that can't be moved there.
    static func isTrashUnavailable(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.featureUnsupported.rawValue
    }

    /// A name that can safely be appended to a folder path: no path separator and not
    /// "."/"..". Otherwise appendingPathComponent builds a path OUTSIDE the current
    /// folder — verified: renaming to "../escaped.txt" moved the file one level up, and
    /// it simply disappeared from view. Finder doesn't accept such names either. One
    /// check for rename, creating a folder/file, archive names and workspace names.
    /// The rules live in BatchRenamePlan: it has no dependencies and is exercised by a
    /// real harness, and keeping a second copy of the same conditions here would mean
    /// them drifting apart.
    static func isValidItemName(_ name: String) -> Bool {
        BatchRenamePlan.isValidName(name)
    }

    /// Error text for the UI when a name fails isValidItemName.
    static let invalidNameMessage = "A name can’t be empty or contain “/”."

    func rename(item: FileItem, to newName: String, completion: @escaping @MainActor (Error?) -> Void) {
        // The last line of defense: the caller has already checked the name
        // (AppState.rename), but every rename goes through this one path — the check
        // is repeated here so a new caller can't bypass it by oversight.
        guard Self.isValidItemName(newName) else {
            Task { @MainActor in completion(CocoaError(.fileWriteInvalidFileName)) }
            return
        }
        DiskOperationQueue.shared.addOperation {
            let dst = item.url.deletingLastPathComponent().appendingPathComponent(newName)
            var failure: Error?
            do { try FileManager.default.moveItem(at: item.url, to: dst) } catch { failure = error }
            let result = failure
            Task { @MainActor in completion(result) }
        }
    }

    /// A copy next to the original ("file.txt" -> "file 2.txt").
    func duplicate(
        items: [FileItem],
        control: OperationControl = OperationControl(),
        onProgress: @escaping ProgressHandler = { _ in },
        completion: @escaping @MainActor ([(src: URL, dst: URL)]) -> Void
    ) {
        DiskOperationQueue.shared.addOperation {
            var errors: [String] = []
            var performed: [(src: URL, dst: URL)] = []
            let reporter = Self.makeReporter(control, onProgress)
            let totals = Self.measure(items, url: { $0.url }, reporter: reporter, needsWalk: { _ in true })
            for (index, item) in items.enumerated() {
                guard let totals, reporter.checkpoint() else { break }
                defer { reporter.settle(files: totals[index].files, bytes: totals[index].bytes) }
                let dst = Self.uniqueURL(for: item.url)
                let foreignTarget = !PlainCopy.volumeStoresExtendedAttributes(dst.deletingLastPathComponent())
                do {
                    try Self.copy(item.url, to: dst, foreignTarget: foreignTarget, reporter: reporter)
                    performed.append((item.url, dst))
                } catch is CancellationError {
                    break
                } catch {
                    errors.append("\(item.name): \(error.localizedDescription)")
                }
            }
            reporter.finish()
            control.hadFailures = !errors.isEmpty
            let collectedErrors = errors
            let collectedPairs = performed
            Task { @MainActor in
                completion(collectedPairs)
                Self.showErrors(collectedErrors)
            }
        }
    }

    /// Delete bypassing the Trash.
    func deletePermanently(
        items: [FileItem],
        control: OperationControl = OperationControl(),
        onProgress: @escaping ProgressHandler = { _ in },
        completion: @escaping @MainActor () -> Void
    ) {
        DiskOperationQueue.shared.addOperation {
            var errors: [String] = []
            let reporter = Self.makeReporter(control, onProgress)
            // Deleting takes time per file, not per byte, so sizes are left out.
            let totals = Self.measure(items, url: { $0.url }, reporter: reporter, countsBytes: false, needsWalk: { _ in true })
            for (index, item) in items.enumerated() {
                guard let totals, reporter.checkpoint() else { break }
                defer { reporter.settle(files: totals[index].files, bytes: 0) }
                do {
                    do {
                        try TreeOperations.remove(item.url, reporter: reporter)
                    } catch let error where !(error is CancellationError) {
                        // Common causes of "…you don't have permission…": a locked
                        // (immutable/uchg — Finder's "Locked") item or a subfolder without
                        // write permission. The user has already confirmed the permanent
                        // delete — like Finder, clear the locks/add write across the whole
                        // subtree and try again; an error is reported only if that fails
                        // too.
                        TreeOperations.makeDeletable(item.url)
                        try FileManager.default.removeItem(at: item.url)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    errors.append("\(item.name): \(error.localizedDescription)")
                }
            }
            reporter.finish()
            control.hadFailures = !errors.isEmpty
            let collectedErrors = errors
            Task { @MainActor in
                completion()
                Self.showErrors(collectedErrors)
            }
        }
    }

    /// true if `destination` is `source` itself or a subfolder of it (component-wise path
    /// comparison with symlinks resolved — to catch real nesting through a link too). Used
    /// to prevent copying/moving a folder into itself (which would recurse). Always false
    /// for a file source (nothing is nested in a file).
    static func destinationIsWithinSource(_ destination: URL, source: URL) -> Bool {
        let srcComponents = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let dstComponents = destination.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        // Compare by components (not by URL) — a trailing slash/representation doesn't
        // get in the way.
        if srcComponents == dstComponents { return true }
        guard dstComponents.count > srcComponents.count else { return false }
        return Array(dstComponents.prefix(srcComponents.count)) == srcComponents
    }

    /// Makes ONE copy of `source` at `finalDst` when `finalDst` lies INSIDE `source`
    /// (copying a folder into itself). A plain copyItem would loop here, so first the
    /// source's contents are snapshotted into a temporary folder on the same volume but
    /// OUTSIDE its subtree (`.itemReplacementDirectory` — the system temp, not inside
    /// source), and then the snapshot is moved into place. A move within a volume is a
    /// rename, so there's exactly one copy and it doesn't contain itself. The temporary
    /// folder is always cleaned up.
    static func copyIntoSelf(source: URL, to finalDst: URL, reporter: OperationReporter) throws {
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: finalDst.deletingLastPathComponent(), create: true)
        defer { try? fm.removeItem(at: staging) }
        let snapshot = staging.appendingPathComponent(source.lastPathComponent)
        try TreeOperations.copy(source, to: snapshot, skipsSetAside: true, reporter: reporter)   // snapshot outside the source — no recursion
        try fm.moveItem(at: snapshot, to: finalDst)  // move into place (same volume → rename)
    }

    /// "file.txt" -> "file 2.txt" if the name is taken.
    /// Whether an error means "no permission to write here" (a root-owned folder like
    /// /Users), as opposed to anything else (disk full, name taken…). Only these are worth
    /// offering to retry as an administrator.
    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileWriteNoPermission.rawValue { return true }
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError) ?? ns
        return posix.domain == NSPOSIXErrorDomain && (posix.code == Int(EACCES) || posix.code == Int(EPERM))
    }

    enum PrivilegedResult { case success, cancelled, failed(String) }

    /// Runs a command as root behind the system administrator password prompt. Goes through
    /// `do shell script … with administrator privileges`, so every argument is single-quoted
    /// for the shell and the whole command escaped as an AppleScript string literal (verified
    /// against names with quotes, backslashes, `$(…)`, backticks and semicolons). Must run on
    /// the main thread: it shows UI and blocks until it's answered.
    ///
    /// The prompt is password-only. Authorization Services (`AuthorizationCopyRights` +
    /// `AuthorizationExecuteWithPrivileges`) was tried for Touch ID and gives the same
    /// password-only dialog on macOS 27: for an ad-hoc signed, non-notarized app the system
    /// shows its "Apple could not verify this app" variant without Touch ID. Revisit once the
    /// app has a Developer ID.
    @MainActor
    static func runWithAdministratorPrivileges(_ arguments: [String]) -> PrivilegedResult {
        let shellQuoted = arguments
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
        let literal = "\"" + shellQuoted
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        var errorInfo: NSDictionary?
        NSAppleScript(source: "do shell script \(literal) with administrator privileges")?
            .executeAndReturnError(&errorInfo)
        guard let errorInfo else { return .success }
        // -128 is "User canceled." — dismissing the password prompt isn't an error.
        if (errorInfo[NSAppleScript.errorNumber] as? Int) == -128 { return .cancelled }
        return .failed(errorInfo[NSAppleScript.errorMessage] as? String ?? "The command failed.")
    }

    static func uniqueURL(for url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        var i = 2
        while true {
            var candidate = dir.appendingPathComponent("\(base) \(i)")
            if !ext.isEmpty { candidate = candidate.appendingPathExtension(ext) }
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            i += 1
        }
    }

    /// Shown after the completion, so the operation is over (row gone, undo recorded) while
    /// the alert waits. A long list is cut: an alert taller than the screen hides its button.
    @MainActor
    static func showErrors(_ errors: [String], title: String = "Some Operations Failed") {
        guard !errors.isEmpty else { return }
        let shown = 12
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = errors.prefix(shown).joined(separator: "\n")
            + (errors.count > shown ? "\n…and \(errors.count - shown) more." : "")
        alert.alertStyle = .warning
        OperationCenter.shared.report(alert)
    }
}
