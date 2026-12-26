import AppKit
import Combine
import SwiftUI

/// The AppKit application delegate (the entry point is `main.swift`). Owns the
/// lifecycle: installing the menu, restoring the session, creating tabs, saving on
/// quit. Implements `newWindowForTab(_:)` — the action of the native "+" button in
/// the tab bar.
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// The static "create a tab" entry point — the New Tab menu item and the toolbar "+" are
    /// wired to it.
    @MainActor static func requestNewTab() { AppWindowManager.shared.requestNewTab() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Theme before creating windows: the app's appearance has to be set before AppKit
        // draws the first window, otherwise it flashes system colors (see Theme.swift).
        ThemeStore.shared.applyToApp()
        // Our own AppKit menu (see MainMenu.swift) and the bridges for opening
        // auxiliary windows.
        MainMenuController.shared.install()
        MainMenuController.openHelpWindow = { AppWindowManager.shared.openHelp() }
        MainMenuController.openSettingsWindow = { AppWindowManager.shared.openSettings() }
        MainMenuController.openGetInfoWindow = { AppWindowManager.shared.openGetInfo($0) }
        AppWindowManager.shared.openInitialWindows()
        NSApp.activate(ignoringOtherApps: true)
        UpdateChecker.shared.start()
    }

    @MainActor @objc func newWindowForTab(_ sender: Any?) {
        Self.requestNewTab()
    }

    /// Not during an operation: AppKit also counts alerts, so with no other window on screen
    /// dismissing the question below made it quit — that is, ask — a second time, and "Finish,
    /// Then Quit" was forgotten. Closing the last main window asks by itself (windowShouldClose).
    @MainActor
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !OperationCenter.shared.isBusy
    }

    /// Quitting in the middle of a copy used to cut it off without a word, leaving an
    /// unfinished file. Closing the last window comes here too (windowShouldClose).
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let center = OperationCenter.shared
        center.forgetIdleHandlers()   // ⌘Q again while "Finish, Then Quit" is waiting: ask anew
        guard center.isBusy else { return .terminateNow }
        let titles = center.running.map(\.title)
        let alert = NSAlert()
        alert.messageText = titles.count == 1 ? "An operation is still running." : "\(titles.count) operations are still running."
        alert.informativeText = titles.prefix(5).joined(separator: "\n") + (titles.count > 5 ? "\n…" : "")
            + "\n\nIf you stop now, unfinished copies are removed; what is already done stays."
        alert.addButton(withTitle: "Finish, Then Quit")
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        let answer = alert.runModal()
        // Everything may have finished while the question was on screen.
        guard center.isBusy else { return answer == .alertThirdButtonReturn ? .terminateCancel : .terminateNow }
        switch answer {
        case .alertFirstButtonReturn:
            // The app stays usable meanwhile, so it isn't .terminateLater (that runs a modal loop).
            center.resumeAll()
            center.whenIdle { NSApp.terminate(nil) }
            return .terminateCancel
        case .alertSecondButtonReturn:
            center.cancelAll()
            center.whenIdle { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        default:
            return .terminateCancel
        }
    }

    /// macOS 14+ asks the delegate about this and logs a warning if there's no answer.
    /// The app saves its window state itself (WindowStateStore) and puts nothing into
    /// the restorable archive, so secure decoding is enabled.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        let states = AppStateRegistry.liveStates.map { $0.snapshotWindowState() }
        WindowStateStore.save(states)
    }
}

/// Space = Quick Look (see QuickLookController.swift), as in Finder. It's caught by an
/// app-wide keyDown monitor rather than inside the modes themselves, so as not to take
/// first responder away from the table in List mode — that already broke native click
/// navigation once (see the comment in PaneView.swift about the known limitation with the
/// empty area). The monitor is app-wide, but the event is accepted only if it's addressed
/// to THIS window specifically — so a space typed in a text field of a sheet/alert opened
/// on top (they have their own NSWindow) never gets here.
final class QuickLookMonitoringView: NSView {
    var appState: AppState?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window, event.keyCode == 49 else { return event }
            if window.firstResponder is NSTextView { return event }
            guard let urls = self.appState?.activePane.selectedItems.map(\.url), !urls.isEmpty else { return event }
            QuickLookCoordinator.shared.toggle(urls: urls)
            return nil
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

struct QuickLookKeyCatcher: NSViewRepresentable {
    let appState: AppState

    func makeNSView(context: Context) -> QuickLookMonitoringView {
        let view = QuickLookMonitoringView()
        view.appState = appState
        return view
    }

    func updateNSView(_ nsView: QuickLookMonitoringView, context: Context) {
        nsView.appState = appState
    }
}


/// A folder/file whose name already exists at the destination — waiting for the user's
/// decision.
struct PendingConflict: Identifiable {
    let id = UUID()
    let item: FileItem
    /// What's already there; nil if it can't be read.
    let existing: FileItem?
    let destination: URL
    let mode: TransferMode
    /// Both are plain folders that can be combined.
    let canMerge: Bool
    /// Conflicts of the same kind (canMerge) still to be asked about after this one.
    let remaining: Int
}

/// A permanent delete awaiting confirmation — unlike "Move to Trash", it can't
/// be undone; the files are physically erased.
struct PendingPermanentDelete: Identifiable {
    let id = UUID()
    let items: [FileItem]
    let pane: PaneViewModel
    /// Asked for Move to Trash, but the volume has none.
    var hasNoTrash = false
}

/// A batch-rename request handed to the sheet. Holds the pane itself, because after
/// applying it's that pane that has to be re-read and have its selection restored.
@MainActor
struct PendingBatchRename: Identifiable {
    let id = UUID()
    let items: [FileItem]
    let pane: PaneViewModel
}

/// Waiting for the name/format/password choice in CreateArchiveView.
struct PendingArchiveCreation: Identifiable {
    let id = UUID()
    let items: [FileItem]
    let pane: PaneViewModel
}

/// Extraction hit a password prompt — waiting for input in the dialog, after
/// which extraction is retried with the given password.
struct PendingArchiveExtraction: Identifiable {
    let id = UUID()
    let item: FileItem
    let pane: PaneViewModel
}

/// Per-window state: the two panes and which one is active.
@MainActor
final class AppState: ObservableObject {
    enum PaneSide { case left, right }

    let leftPane: PaneViewModel
    let rightPane: PaneViewModel
    let favorites = FavoritesStore()
    @Published var activeSide: PaneSide = .left
    /// The info panel. Like showSecondPane, it's window state rather than app state: it
    /// can be open differently in different windows, and it's saved with the session.
    @Published var showInspector = false
    /// The second pane isn't removed from the tree when turned off but collapsed to zero
    /// width (see ContentView.paneContent) — switching the container from HSplitView to a
    /// single View once caused a ~1s freeze from fully recreating the Table inside AppKit
    /// (the same effect that broke the experiment with a 2×2 grid of panes).
    @Published var showSecondPane = true

    /// Values derived from the ACTIVE pane that only the window chrome (window title) and
    /// the sidebar need. Pulled out here so ContentView/the sidebar subscribe to them
    /// rather than to the whole pane model via @ObservedObject: otherwise every selection
    /// change (arrows) redrew the whole window and both panes (measured). They're updated
    /// with de-dup, so a selection step within a non-empty set doesn't touch them — the
    /// window isn't redrawn, only the active pane itself re-renders.
    @Published private(set) var activeDirectoryURL: URL
    @Published private(set) var activeHasSelection = false
    @Published private(set) var activeRecentsMode = false

    private var derivedCancellables: Set<AnyCancellable> = []

    /// If the pane being hidden was the active one, move activity to the left pane,
    /// otherwise commands like Paste/Copy→ would silently target an invisible pane.
    func toggleSecondPane() {
        showSecondPane.toggle()
        if !showSecondPane, activeSide == .right {
            activeSide = .left
        }
    }

    func toggleInspector() { showInspector.toggle() }

    /// Go to a favorite by position. Position rather than a remembered path: the list
    /// can be reordered by dragging, and ⌥⌘1 should lead to whatever is first in the
    /// sidebar right now — the same way Places behave in Dolphin.
    func goToFavorite(at index: Int) {
        let items = favorites.items
        // The only real protection against ⌥⌘7 with three favorites: hiding the menu item
        // doesn't block its shortcut (verified), so the range check has to be here.
        guard items.indices.contains(index) else { return }
        activePane.navigate(to: items[index])
        // Return focus to the pane: after navigating, the arrows should move
        // through files.
        focusActivePane()
    }
    @Published var activeConflict: PendingConflict?
    @Published var pendingPermanentDelete: PendingPermanentDelete?
    @Published var pendingArchiveCreation: PendingArchiveCreation?
    @Published var pendingArchiveExtraction: PendingArchiveExtraction?
    @Published var archiveExtractionPassword = ""
    private let archiveService = ArchiveService()

    /// Operations are app-wide (OperationCenter), not the window's: a copy outlives the tab it
    /// was started from.
    private func beginOperation(_ title: String, snapshot: OperationSnapshot? = nil, isInterruptible: Bool = true) -> OperationProgress {
        OperationCenter.shared.begin(title, snapshot: snapshot, isInterruptible: isInterruptible)
    }

    /// The clipboard is app-wide (FileClipboard), not one per window and tab: an AppState
    /// is created for each of them, and a "cut" known only to its own tab turned a paste
    /// in a neighbouring one into a copy. Only the wiring to the shared state remains
    /// here; the views subscribe to it themselves (see PaneView.clipboard).
    var clipboardMode: ClipboardMode? { FileClipboard.shared.mode }
    var clipboardURLs: Set<URL> { FileClipboard.shared.urls }

    func isCut(_ url: URL) -> Bool { FileClipboard.shared.isCut(url) }

    private let ops = FileOperationService()

    /// The undo stack lives in UndoHistory (Models/UndoHistory.swift) — together with
    /// the check that entries still apply to the current state of the disk. It's app-wide
    /// and persisted (UndoHistoryStore): every window and tab works on the same history,
    /// and it survives a relaunch.
    var canUndo: Bool { UndoHistoryStore.shared.canUndo }
    var canRedo: Bool { UndoHistoryStore.shared.canRedo }
    /// Titles for the menu items: "Undo Rename" instead of a faceless "Undo".
    var undoLabel: String? { UndoHistoryStore.shared.history.undoLabel }
    var redoLabel: String? { UndoHistoryStore.shared.history.redoLabel }

    /// A transfer waiting for answers about taken names.
    private struct ConflictSession {
        let items: [FileItem]
        let destination: URL
        let mode: TransferMode
        /// Still to be asked about, first one on screen.
        var conflicts: [PendingConflict]
        var resolutions: [FileItem.ID: ConflictAction] = [:]
        /// "Do the same for the rest", separately for folders (true) and everything else.
        var forAll: [Bool: ConflictChoice] = [:]
        let completion: () -> Void
    }

    /// First come, first served: a second transfer started while a dialog is open waits its
    /// turn (it used to overwrite the state of the first).
    private var conflictSessions: [ConflictSession] = []

    /// The window this AppState belongs to. Set in MarliaWindowController; the (AppKit)
    /// main menu uses it to find the active window's state — see
    /// AppStateRegistry.activeState.
    weak var window: NSWindow?

    /// A "focus the active pane" signal counter. Bumped after a window/tab is created (see
    /// focusActivePane / AppWindowManager); the active PaneView takes first responder on a
    /// change — otherwise the AppKit split leaves it on the sidebar.
    @Published var paneFocusNonce = 0

    /// Asks the active pane to take keyboard focus (see paneFocusNonce).
    func focusActivePane() { paneFocusNonce += 1 }

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        leftPane = PaneViewModel(url: home)
        rightPane = PaneViewModel(url: home)
        activeDirectoryURL = home
        AppStateRegistry.register(self)

        // Recompute the derived values when the active pane changes or any of the
        // sources in EITHER pane changes. async — the @Published publisher fires in
        // willSet (before the property is written), so the pane is read on the next
        // tick, once the new value is in place; the de-dup in recomputeActiveDerived
        // suppresses idle updates.
        let recompute: () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.recomputeActiveDerived() }
        }
        $activeSide.dropFirst().sink { _ in recompute() }.store(in: &derivedCancellables)
        for pane in [leftPane, rightPane] {
            pane.$currentURL.dropFirst().sink { _ in recompute() }.store(in: &derivedCancellables)
            pane.$selection.dropFirst().sink { _ in recompute() }.store(in: &derivedCancellables)
            pane.$recentsMode.dropFirst().sink { _ in recompute() }.store(in: &derivedCancellables)
        }
    }

    private func recomputeActiveDerived() {
        let pane = activePane
        if activeDirectoryURL != pane.currentURL { activeDirectoryURL = pane.currentURL }
        let hasSelection = !pane.selection.isEmpty
        if activeHasSelection != hasSelection { activeHasSelection = hasSelection }
        if activeRecentsMode != pane.recentsMode { activeRecentsMode = pane.recentsMode }
    }

    var activePane: PaneViewModel { activeSide == .left ? leftPane : rightPane }
    var passivePane: PaneViewModel { activeSide == .left ? rightPane : leftPane }

    /// Make a pane active with de-dup: @Published sends objectWillChange even for an
    /// equal value, so an unconditional `activeSide = side` on every click (including in
    /// the already-active pane) redrew the whole window. Assign only on a real change.
    func activate(_ side: PaneSide) {
        if activeSide != side { activeSide = side }
    }

    // MARK: Saving/restoring window state (tabs, open directories, view mode)

    func snapshotWindowState() -> WindowState {
        WindowState(
            leftPath: leftPane.currentURL.path,
            leftViewMode: leftPane.viewMode.rawValue,
            rightPath: rightPane.currentURL.path,
            rightViewMode: rightPane.viewMode.rawValue,
            showSecondPane: showSecondPane,
            showInspector: showInspector,
            frame: window.map { NSStringFromRect($0.frame) } ?? ""
        )
    }

    func restore(from state: WindowState) {
        showSecondPane = state.showSecondPane
        showInspector = state.showInspector
        if FileManager.default.fileExists(atPath: state.leftPath) {
            leftPane.navigate(to: URL(fileURLWithPath: state.leftPath))
        }
        if let mode = ViewMode(rawValue: state.leftViewMode) {
            leftPane.viewMode = mode
        }
        if FileManager.default.fileExists(atPath: state.rightPath) {
            rightPane.navigate(to: URL(fileURLWithPath: state.rightPath))
        }
        if let mode = ViewMode(rawValue: state.rightViewMode) {
            rightPane.viewMode = mode
        }
    }

    // MARK: Clipboard (⌘C / ⌘X / ⌘V)

    /// With nothing selected, ⌘C copies the current directory's path as text —
    /// handy for pasting it into another app or back via ⌘V.
    func copySelection() {
        let items = activePane.selectedItems
        if items.isEmpty {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(activePane.currentURL.path, forType: .string)
        } else {
            copySelection(items)
        }
    }

    func cutSelection() { cutSelection(activePane.selectedItems) }

    func copySelection(_ items: [FileItem]) { setClipboard(items, mode: .copy) }
    func cutSelection(_ items: [FileItem]) { setClipboard(items, mode: .cut) }

    /// Add to Clipboard (⇧⌘C) / Add to Cut (⇧⌘X): gather from several folders, paste once.
    func addSelectionToClipboard(mode: ClipboardMode) {
        setClipboard(activePane.selectedItems, mode: mode, append: true)
    }

    private func setClipboard(_ items: [FileItem], mode: ClipboardMode, append: Bool = false) {
        guard !items.isEmpty else { return }
        // Copying a symbolic link (e.g. from a Workspace) puts the real file on the
        // pasteboard, not the link itself — pasting elsewhere produces a real copy of
        // the contents. Cut deliberately doesn't do this: it must move the link
        // itself (rather than pulling the original out of its real location).
        let urls = mode == .copy ? items.map { $0.url.resolvingSymlinksInPath() } : items.map(\.url)
        if append { FileClipboard.shared.add(urls, mode: mode) } else { FileClipboard.shared.set(urls, mode: mode) }
    }

    func selectAllInActive() {
        activePane.selection = Set(activePane.items.map(\.id))
    }

    // MARK: Menu bar commands
    //
    // The HIG requires everything the app can do to be available from the menu bar,
    // with the context menu only speeding up access. These commands used to exist
    // ONLY inside PaneView.contextNSMenu (i.e. on right-click), so here they're
    // reshaped into methods on the active pane — MainMenuController calls them,
    // while the context menu keeps working on the items under the cursor.

    func openSelection() {
        guard let item = activePane.selectedItems.first else { return }
        activePane.open(item)
    }

    func quickLookSelection() {
        let urls = activePane.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        QuickLookCoordinator.shared.toggle(urls: urls)
    }

    func showSelectionInFinder() {
        let urls = activePane.selectedItems.map(\.url)
        NSWorkspace.shared.activateFileViewerSelecting(urls.isEmpty ? [activePane.currentURL] : urls)
    }

    /// Paths of the selection to the clipboard (⌥⌘C — like Finder's "Copy as
    /// Pathname"). With no selection, the folder's own path is copied.
    func copySelectionPath() {
        let items = activePane.selectedItems
        let paths = items.isEmpty ? [activePane.currentURL.path] : items.map(\.url.path)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(paths.joined(separator: "\n"), forType: .string)
    }

    func openActiveInTerminal() { Self.openInTerminal(activePane.currentURL) }

    /// The common entry point for the menu item and the pane's context menu.
    static func openInTerminal(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Terminal", url.path]
        try? process.run()
    }

    func compressSelection() {
        let items = activePane.selectedItems
        guard !items.isEmpty else { return }
        compress(items: items, in: activePane)
    }

    /// Whether the selection is an archive — this decides whether Extract / View
    /// Contents are available.
    var selectedArchive: FileItem? {
        guard let item = activePane.selectedItems.first, activePane.selectedItems.count == 1,
              ArchiveFormat(url: item.url) != nil else { return nil }
        return item
    }

    func extractSelection() {
        guard let item = selectedArchive else { return }
        extractArchive(item: item, in: activePane)
    }

    func addSelectionToFavorites() {
        guard let item = activePane.selectedItems.first, item.isNavigableFolder else {
            favorites.add(activePane.currentURL)
            return
        }
        favorites.add(item.url)
    }

    func renameSelection() { activePane.renameRequest = activePane.selectedItems.first?.id }

    // MARK: Navigation (Go menu)

    func goBackActive() { activePane.goBack() }
    func goForwardActive() { activePane.goForward() }
    func goUpActive() { activePane.goUp() }
    func goHomeActive() { activePane.navigate(to: FileManager.default.homeDirectoryForCurrentUser) }
    func showRecentsActive() { activePane.showRecents() }

    /// The "Connect to Server" sheet lives in the sidebar — from the menu bar it's
    /// raised with a flag (the sheet itself stayed where it was, so it isn't
    /// duplicated in two places).
    @Published var isConnectingToServer = false
    /// The select-by-pattern sheet is open.
    @Published var isSelectingByPattern = false
    /// The batch-rename sheet is open (with the items it will apply to).
    @Published var pendingBatchRename: PendingBatchRename?

    func beginBatchRename() {
        let items = activePane.selectedItems
        guard !items.isEmpty else { return }
        pendingBatchRename = PendingBatchRename(items: items, pane: activePane)
    }

    func applyBatchRename(_ plan: [(url: URL, newName: String)], in pane: PaneViewModel) {
        pendingBatchRename = nil
        guard !plan.isEmpty else { return }
        let op = beginOperation("Renaming \(plan.count) items", isInterruptible: false)
        ops.batchRename(plan) { performed in
            OperationCenter.shared.end(op)
            guard !performed.isEmpty else { return }
            Self.record(.batchRename(pairs: performed))
            // The selection moves to the new names: losing fifty just-renamed files from
            // the selection would mean hunting for them again by eye.
            pane.reload()
            let renamed = Set(performed.map(\.to.standardizedFileURL))
            pane.whenLoaded {
                pane.selection = Set(pane.items.filter { renamed.contains($0.url.standardizedFileURL) }.map(\.id))
            }
        }
    }

    func toggleFilterBar() { activePane.isFilterBarVisible.toggle() }

    func invertSelectionInActivePane() { activePane.invertSelection() }

    func beginSelectByPattern() { isSelectingByPattern = true }

    func applyPatternSelection(_ pattern: String) {
        activePane.selectMatching(pattern: pattern)
        isSelectingByPattern = false
        // The selection changed programmatically — return focus to the pane, otherwise
        // the arrows go nowhere after the sheet closes.
        focusActivePane()
    }
    func connectToServer() { isConnectingToServer = true }

    // MARK: View of the active pane (View menu)

    func setViewMode(_ mode: ViewMode) { activePane.viewMode = mode }
    func setSortActive(_ field: SortField) { activePane.setSort(field) }
    func setGroupActive(_ field: GroupField) { activePane.groupBy = field }

    /// Pastes from the system pasteboard, so it works with files copied in
    /// Finder too. "Cut" is recognized only for what was cut by this same app —
    /// in which case the sources are moved.
    func pasteIntoActive() { paste(into: activePane) }

    func paste(into pane: PaneViewModel) {
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: nil)?
            .compactMap { $0 as? URL } ?? []
        guard !urls.isEmpty else {
            // There are no files on the pasteboard — maybe there's a text path (e.g.
            // copied via ⌘C with no selection, or from somewhere else): navigate to it.
            if let text = NSPasteboard.general.string(forType: .string) {
                pastePath(text, into: pane)
            }
            return
        }
        let items = urls.compactMap(FileItem.init)
        // The "cut" flag comes from the shared clipboard: it also checks that nobody
        // has put anything on top of our write since ⌘X.
        let isCut = FileClipboard.shared.isCutPending && Set(urls) == FileClipboard.shared.urls
        if isCut { FileClipboard.shared.clear() } else { FileClipboard.shared.endCollecting() }
        transfer(items: items, to: pane.currentURL, mode: isCut ? .move : .copy) { [weak self] in
            pane.reload()
            if isCut { self?.activePane.reload(); self?.passivePane.reload() }
        }
    }

    /// Supports "~" and trims spaces/newlines — handy if the path was copied
    /// from Terminal with a trailing newline.
    private func pastePath(_ text: String, into pane: PaneViewModel) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        pane.navigate(to: URL(fileURLWithPath: expanded).resolvingSymlinksInPath())
    }

    func duplicateSelection() { duplicate(items: activePane.selectedItems, in: activePane) }

    func duplicate(items: [FileItem], in pane: PaneViewModel) {
        guard !items.isEmpty else { return }
        let op = beginOperation("Duplicating \(items.count == 1 ? items[0].name : "\(items.count) items")", snapshot: OperationSnapshot())
        ops.duplicate(items: items, control: op.control, onProgress: { [weak op] in op?.apply($0) }) { [weak self] pairs in
            if !pairs.isEmpty { Self.record(.transfer(mode: .copy, pairs: pairs)) }
            OperationCenter.shared.end(op)
            pane.reload()
        }
    }

    func deletePermanently() { deletePermanently(items: activePane.selectedItems, from: activePane) }

    /// A permanent delete can't be recovered via undo — the data is physically
    /// erased, so confirmation is requested first (see confirmPermanentDelete()).
    func deletePermanently(items: [FileItem], from pane: PaneViewModel) {
        guard !items.isEmpty else { return }
        pendingPermanentDelete = PendingPermanentDelete(items: items, pane: pane)
    }

    func confirmPermanentDelete() {
        guard let pending = pendingPermanentDelete else { return }
        pendingPermanentDelete = nil
        let label = pending.items.count == 1 ? pending.items[0].name : "\(pending.items.count) items"
        let op = beginOperation("Deleting \(label)", snapshot: OperationSnapshot())
        ops.deletePermanently(items: pending.items, control: op.control, onProgress: { [weak op] in op?.apply($0) }) { [weak self] in
            OperationCenter.shared.end(op)
            pending.pane.reload()
        }
    }

    // MARK: Archives (ZIP / tar.gz / tar.bz2 / tar.xz — see ArchiveService)

    func compress(items: [FileItem], in pane: PaneViewModel) {
        guard !items.isEmpty else { return }
        pendingArchiveCreation = PendingArchiveCreation(items: items, pane: pane)
    }

    func createArchive(name: String, format: ArchiveFormat, password: String) {
        guard let pending = pendingArchiveCreation else { return }
        pendingArchiveCreation = nil
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard FileOperationService.isValidItemName(trimmedName) else {
            pending.pane.errorMessage = FileOperationService.invalidNameMessage
            return
        }
        let destination = FileOperationService.uniqueURL(
            for: pending.pane.currentURL.appendingPathComponent(trimmedName).appendingPathExtension(format.fileExtension)
        )
        let op = beginOperation("Compressing \(pending.items.count == 1 ? pending.items[0].name : "\(pending.items.count) items")")
        archiveService.createArchive(items: pending.items, destination: destination, format: format, password: password, control: op.control) { [weak pane = pending.pane] result in
            OperationCenter.shared.end(op)
            if case .failure(let error) = result, !(error is CancellationError) {
                pane?.errorMessage = error.localizedDescription
            }
            pane?.reload()
        }
    }

    func extractArchive(item: FileItem, in pane: PaneViewModel) {
        attemptExtract(item: item, pane: pane, password: nil)
    }

    private func attemptExtract(item: FileItem, pane: PaneViewModel, password: String?) {
        guard let format = ArchiveFormat(url: item.url) else { return }
        let destination = FileOperationService.uniqueURL(
            for: item.url.deletingLastPathComponent().appendingPathComponent(format.baseName(for: item.url))
        )
        let op = beginOperation("Extracting \(item.name)")
        archiveService.extractArchive(
            url: item.url, format: format, destination: destination, password: password, control: op.control,
            onProgress: { [weak op] done, total in
                op?.total = total
                op?.completed = done
            }
        ) { [weak self, weak pane] result in
            OperationCenter.shared.end(op)
            switch result {
            case .success:
                pane?.reload()
            case .failure(let error):
                if case ArchiveService.ArchiveError.passwordRequired = error, let pane {
                    self?.archiveExtractionPassword = ""
                    self?.pendingArchiveExtraction = PendingArchiveExtraction(item: item, pane: pane)
                } else if !(error is CancellationError) {
                    pane?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func retryArchiveExtraction() {
        guard let pending = pendingArchiveExtraction else { return }
        pendingArchiveExtraction = nil
        let password = archiveExtractionPassword
        // Don't keep the password in @Published longer than needed: the value has
        // already been copied into a local variable, while the field in AppState
        // lives as long as the window.
        archiveExtractionPassword = ""
        attemptExtract(item: pending.item, pane: pending.pane, password: password)
    }

    func toggleActivePane() {
        activeSide = activeSide == .left ? .right : .left
    }

    /// ⌘← / ⌘→ (Total Commander's Ctrl+← / Ctrl+→): show a folder in the left / right pane.
    /// The folder is the selected one when exactly one folder is selected, otherwise the
    /// active pane's current folder — so ⌘→ on a file mirrors this location on the right.
    /// The target may be the active pane itself: then it simply enters the selected folder.
    func openInPane(_ side: PaneSide) {
        let source = activePane
        let selected = source.selectedItems
        let folder: URL
        if selected.count == 1, selected[0].isNavigableFolder {
            // A symlinked folder (e.g. inside a Workspace) must be resolved first, or
            // reload() fails with ENOTDIR (see CLAUDE.md).
            folder = selected[0].url.resolvingSymlinksInPath()
        } else {
            folder = source.currentURL
        }
        if side == .right, !showSecondPane { showSecondPane = true }
        let target = side == .left ? leftPane : rightPane
        target.navigate(to: folder)
        // Files: the other pane shows the same folder with the same files selected, so
        // the file you were on is where you land.
        if folder == source.currentURL, target !== source, !selected.isEmpty {
            let names = Set(selected.map(\.name))
            target.whenLoaded {
                target.selection = Set(target.items.filter { names.contains($0.name) }.map(\.id))
            }
        }
    }

    // MARK: Largest Files (⌥⌘L, see Views/LargestFilesView.swift)

    func showLargestFiles() {
        let pane = activePane
        let root = pane.currentURL
        AppWindowManager.shared.openLargestFiles(root) { [weak self, weak pane] url in
            guard let self, let pane else { return }
            self.reveal(url, in: pane)
        }
    }

    /// Opens the item's folder in `pane` and selects it, bringing this window forward.
    /// A hidden file (a cache, a dotfile) would not be in the list, so hidden files get
    /// turned on for it rather than silently selecting nothing.
    private func reveal(_ url: URL, in pane: PaneViewModel) {
        let name = url.lastPathComponent
        // A symlinked folder must be resolved first (see CLAUDE.md, ENOTDIR).
        pane.navigate(to: url.deletingLastPathComponent().resolvingSymlinksInPath())
        pane.whenLoaded {
            if !pane.items.contains(where: { $0.name == name }), !pane.showHidden {
                pane.showHidden = true   // reloads
            }
            pane.whenLoaded {
                if let item = pane.items.first(where: { $0.name == name }) { pane.selection = [item.id] }
            }
        }
        activate(pane === leftPane ? .left : .right)
        window?.makeKeyAndOrderFront(nil)
        focusActivePane()
    }

    // MARK: User commands (Commands menu, see Models/UserCommands.swift)

    /// Runs a user command against the active pane: selected paths as arguments, the
    /// folders in MARLIA_* variables. It shows in the operations HUD; pause and cancel go
    /// to the script's whole process group, so whatever it started stops too.
    func runUserCommand(_ command: UserCommand) {
        let pane = activePane
        let context = UserCommandRunner.Context(
            directory: pane.currentURL,
            otherDirectory: showSecondPane ? passivePane.currentURL : nil,
            selection: pane.selectedItems.map(\.url))
        let op = beginOperation("Running “\(command.name)”")
        let control = op.control
        let script = command.script
        DispatchQueue.global(qos: .userInitiated).async {
            let result = UserCommandRunner.run(script, context: context) { pid in
                control.setPauseHandlers(pause: { UserCommandRunner.signal(pid, SIGSTOP) },
                                         resume: { UserCommandRunner.signal(pid, SIGCONT) })
                control.setCancelHandler {
                    // A stopped process can't act on SIGTERM, so resume it first (the same
                    // trap as with paused archive processes, see CLAUDE.md).
                    UserCommandRunner.signal(pid, SIGCONT)
                    UserCommandRunner.signal(pid, SIGTERM)
                }
            }
            Task { @MainActor [weak self] in
                control.hadFailures = result.status != 0
                OperationCenter.shared.end(op)
                guard let self else { return }
                if command.refreshAfter {
                    self.leftPane.reload()
                    self.rightPane.reload()
                }
                self.presentUserCommandResult(command, result)
            }
        }
    }

    /// Output in a sheet: on failure always (with the exit code), on success only when the
    /// command asks for it. Nothing after a cancel — the user stopped it on purpose.
    private func presentUserCommandResult(_ command: UserCommand, _ result: UserCommandRunner.Result) {
        guard !result.wasCancelled, let window else { return }
        let failed = result.status != 0
        guard failed || command.output == .always else { return }
        let alert = NSAlert()
        alert.alertStyle = failed ? .warning : .informational
        alert.messageText = failed ? "“\(command.name)” failed (exit code \(result.status))" : command.name
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            alert.informativeText = "The script printed nothing."
        } else {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: 0, y: 0, width: 560, height: 260)
            if let view = scroll.documentView as? NSTextView {
                view.isEditable = false
                view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                view.string = text
                view.scrollToEndOfDocument(nil)
            }
            alert.accessoryView = scroll
        }
        alert.beginSheetModal(for: window)
    }

    /// Compare Folders (⇧F2): selects in each pane what the other one lacks or holds an
    /// older copy of (the rules are in FolderComparison). It compares what the panes show,
    /// so hidden files count only while they're shown and an active filter narrows it.
    func compareFolders() {
        if !showSecondPane { showSecondPane = true }
        func entries(_ pane: PaneViewModel) -> [FolderComparison.Entry] {
            pane.items.map { .init(name: $0.name, isFolder: $0.isNavigableFolder, size: $0.size, modified: $0.modified) }
        }
        let result = FolderComparison.compare(left: entries(leftPane), right: entries(rightPane))
        leftPane.selection = Set(leftPane.items.filter { result.left.contains($0.name) }.map(\.id))
        rightPane.selection = Set(rightPane.items.filter { result.right.contains($0.name) }.map(\.id))
        // With nothing selected it would look as if the command did nothing at all.
        if result.left.isEmpty, result.right.isEmpty, let window {
            let alert = NSAlert()
            alert.messageText = "No Differences"
            alert.informativeText = "Both folders hold the same items, with the same dates and sizes."
            alert.beginSheetModal(for: window)
        }
    }

    /// Synchronize Folders (⌥⇧F2) between the two panes' folders, opened in its own window.
    func synchronizeFolders() {
        if !showSecondPane { showSecondPane = true }
        AppWindowManager.shared.openFolderSync(left: leftPane.currentURL, right: rightPane.currentURL) { [weak self] in
            self?.leftPane.reload()
            self?.rightPane.reload()
        }
    }

    func copyToOtherPane() {
        transfer(items: activePane.selectedItems, to: passivePane.currentURL, mode: .copy) { [weak self] in
            self?.passivePane.reload()
        }
    }

    func moveToOtherPane() {
        transfer(items: activePane.selectedItems, to: passivePane.currentURL, mode: .move) { [weak self] in
            self?.activePane.reload()
            self?.passivePane.reload()
        }
    }

    func trashSelection() { trash(items: activePane.selectedItems, from: activePane) }

    func trash(items: [FileItem], from pane: PaneViewModel) {
        guard !items.isEmpty else { return }
        let label = items.count == 1 ? items[0].name : "\(items.count) items"
        let op = beginOperation("Moving \(label) to Trash", snapshot: OperationSnapshot())
        ops.trash(items: items, control: op.control, onProgress: { [weak op] in op?.apply($0) }) { [weak self] pairs, failures in
            OperationCenter.shared.end(op)
            if !pairs.isEmpty { Self.record(.trash(pairs: pairs)) }
            pane.reload()
            // No Trash on this volume: offer to delete for good, as Finder does. It used to
            // fail without a word, and ⌘⌫ on a network share looked broken.
            let noTrash = failures.filter { FileOperationService.isTrashUnavailable($0.error) }.map(\.item)
            if !noTrash.isEmpty {
                self?.pendingPermanentDelete = PendingPermanentDelete(items: noTrash, pane: pane, hasNoTrash: true)
            }
            FileOperationService.showErrors(
                failures.filter { !FileOperationService.isTrashUnavailable($0.error) }
                    .map { "\($0.item.name): \($0.error.localizedDescription)" },
                title: "Couldn’t Move to the Trash")
        }
    }

    func rename(item: FileItem, to newName: String, in pane: PaneViewModel) {
        guard FileOperationService.isValidItemName(newName) else {
            pane.errorMessage = FileOperationService.invalidNameMessage
            return
        }
        let from = item.url
        let to = from.deletingLastPathComponent().appendingPathComponent(newName)
        let op = beginOperation("Renaming \(item.name)", isInterruptible: false)
        ops.rename(item: item, to: newName) { [weak self] error in
            OperationCenter.shared.end(op)
            if let error {
                pane.reload()
                FileOperationService.showErrors([error.localizedDescription], title: "Couldn’t Rename “\(item.name)”")
                return
            }
            Self.record(.rename(from: from, to: to))
            self?.revealIfHidden(newName, in: pane)
            // In Columns mode an already-open (parent) folder can be renamed — then the
            // pane's currentURL contains the OLD name in its path, and reload() on it
            // would fail (the path no longer exists). Replace the stale prefix with the
            // new one and navigate there; otherwise (an ordinary rename of a sibling in
            // the current folder) — a plain reload.
            let fromPath = from.standardizedFileURL.path
            let toPath = to.standardizedFileURL.path
            let curPath = pane.currentURL.standardizedFileURL.path
            if curPath == fromPath || curPath.hasPrefix(fromPath + "/") {
                let suffix = String(curPath.dropFirst(fromPath.count))
                pane.navigate(to: URL(fileURLWithPath: toPath + suffix), recordHistory: false)
            } else {
                pane.reload()
            }
        }
    }

    /// A name starting with a dot makes the item HIDDEN — and it disappears from the pane
    /// if showing hidden files is off. That's exactly how files "vanished" on rename: the
    /// inline editor selects the name without the extension (as Finder does), so "delete
    /// and Enter" left ".pdf" in the field — the file was duly renamed and went out of
    /// view, while the user was sure they had deleted it. Refusing such a name isn't an
    /// option (dot-files are legitimate, .gitignore and the like), so instead of
    /// forbidding it we turn on showing hidden files in this pane: the result of the
    /// operation stays in view, and the "eye" in the path bar shows why the list changed.
    private func revealIfHidden(_ name: String, in pane: PaneViewModel) {
        guard name.hasPrefix("."), !pane.showHidden else { return }
        pane.showHidden = true   // didSet re-reads the directory by itself
    }

    /// Opens a popup with a name field on the active pane (⇧⌘N and the operations
    /// menu).
    func createFolder() {
        activePane.newFolderName = "New Folder"
        activePane.isCreatingFolder = true
    }

    /// The actual creation — called from the popup after the name is entered.
    func createFolder(named name: String, in pane: PaneViewModel) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard FileOperationService.isValidItemName(trimmed) else {
            pane.errorMessage = FileOperationService.invalidNameMessage
            return
        }
        let url = FileOperationService.uniqueURL(for: pane.currentURL.appendingPathComponent(trimmed))
        createItem(at: url, isDirectory: true, in: pane)
    }

    func createFile() {
        activePane.newFileName = "New File"
        activePane.isCreatingFile = true
    }

    func createFile(named name: String, in pane: PaneViewModel) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard FileOperationService.isValidItemName(trimmed) else {
            pane.errorMessage = FileOperationService.invalidNameMessage
            return
        }
        let url = FileOperationService.uniqueURL(for: pane.currentURL.appendingPathComponent(trimmed))
        createItem(at: url, isDirectory: false, in: pane)
    }

    /// Creates the folder/file and reports failure instead of swallowing it. This used to be
    /// `try?` (and an unchecked `createFile`), so in a folder the user can't write to, such
    /// as /Users, nothing happened at all — and an undo entry was still recorded for an item
    /// that didn't exist. A permission error gets Finder's answer: offer to do it as an
    /// administrator.
    private func createItem(at url: URL, isDirectory: Bool, in pane: PaneViewModel) {
        let kind = isDirectory ? "folder" : "file"
        do {
            if isDirectory {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                try Data().write(to: url, options: .withoutOverwriting)
            }
            Self.record(.createItem(url: url, isDirectory: isDirectory))
        } catch where FileOperationService.isPermissionError(error) {
            let folder = FileManager.default.displayName(atPath: pane.currentURL.path)
            let alert = NSAlert()
            alert.messageText = "You don't have permission to create a \(kind) in “\(folder)”."
            alert.informativeText = "Authenticate with an administrator password to create “\(url.lastPathComponent)” anyway. It will be owned by the system (root)."
            alert.addButton(withTitle: "Authenticate…")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let command = isDirectory ? ["/bin/mkdir", url.path] : ["/usr/bin/touch", url.path]
            switch FileOperationService.runWithAdministratorPrivileges(command) {
            case .success where !FileManager.default.fileExists(atPath: url.path):
                // Success is confirmed by the result itself, not only by the exit status.
                showCreateError("Couldn't create the \(kind) “\(url.lastPathComponent)”.", "The command finished, but the \(kind) wasn't created.")
            case .success, .cancelled:
                // No undo entry: undo works with FileManager as the current user and couldn't
                // remove a root-owned item anyway.
                break
            case .failed(let message):
                showCreateError("Couldn't create the \(kind) “\(url.lastPathComponent)”.", message)
            }
        } catch {
            showCreateError("Couldn't create the \(kind) “\(url.lastPathComponent)”.", error.localizedDescription)
        }
        revealIfHidden(url.lastPathComponent, in: pane)
        pane.reload()
    }

    private func showCreateError(_ title: String, _ details: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = details
        alert.runModal()
    }

    func refreshActive() { activePane.reload() }

    // MARK: Item zoom (⌘+ / ⌘− / ⌘0)

    func zoomInActive() { activePane.zoomIn() }
    func zoomOutActive() { activePane.zoomOut() }
    func resetZoomActive() { activePane.resetZoom() }

    // MARK: AirDrop

    /// The same system mechanism as Finder's ("Share → AirDrop") — opens the native
    /// AirDrop window with nearby devices, no UI of our own.
    func airDrop(_ items: [FileItem]) {
        guard !items.isEmpty, let service = NSSharingService(named: .sendViaAirDrop) else { return }
        let urls = items.map(\.url) as [Any]
        guard service.canPerform(withItems: urls) else { return }
        service.perform(withItems: urls)
    }

    func airDropSelection() { airDrop(activePane.selectedItems) }

    // MARK: Copy/move with name-conflict detection

    /// The entry point for copy/move (paste, F5/F6, drag-and-drop). If some names
    /// are already taken in destination, it first asks via the dialog
    /// (replace/skip/keepBoth + "apply to all"), and only then performs the
    /// transfer.
    func transfer(items: [FileItem], to destination: URL, mode: TransferMode, completion: @escaping () -> Void) {
        // Copying/moving "into" a Workspace always means the same as "Add to
        // Workspace": a Workspace exists to refer to originals, not to duplicate data
        // inside itself. Any copy/move/drag whose target is the workspace folder
        // itself is redirected here (WorkspaceStore.add already knows how to skip
        // duplicates and show an alert about it — see WorkspaceStore.swift).
        if WorkspaceStore.isWorkspaceFolder(destination) {
            WorkspaceStore.shared.add(items, to: destination)
            completion()
            return
        }

        // In the background: on a slow disk every one of these lookups can take a while.
        Task {
            let conflicts = await Task.detached(priority: .userInitiated) {
                Self.findConflicts(items: items, destination: destination, mode: mode)
            }.value
            guard !conflicts.isEmpty else {
                self.performTransfer(items: items, to: destination, mode: mode, resolutions: [:], completion: completion)
                return
            }
            self.conflictSessions.append(ConflictSession(
                items: items, destination: destination, mode: mode, conflicts: conflicts, completion: completion))
            if self.conflictSessions.count == 1 { self.advanceConflicts() }
        }
    }

    private nonisolated static func findConflicts(items: [FileItem], destination: URL, mode: TransferMode) -> [PendingConflict] {
        let taken = items.compactMap { item -> (item: FileItem, target: URL, canMerge: Bool)? in
            let target = destination.appendingPathComponent(item.name)
            guard target != item.url, FileManager.default.fileExists(atPath: target.path) else { return nil }
            return (item, target, FileOperationService.canMerge(item.url, into: target))
        }
        return taken.enumerated().map { index, entry in
            PendingConflict(item: entry.item, existing: FileItem(url: entry.target), destination: destination, mode: mode,
                            canMerge: entry.canMerge,
                            remaining: taken[(index + 1)...].filter { $0.canMerge == entry.canMerge }.count)
        }
    }

    /// Shows the next question, answering by itself what "do the same for the rest" covers;
    /// with none left, starts the transfer.
    private func advanceConflicts() {
        while !conflictSessions.isEmpty {
            guard let next = conflictSessions[0].conflicts.first else {
                let session = conflictSessions.removeFirst()
                performTransfer(items: session.items, to: session.destination, mode: session.mode,
                                resolutions: session.resolutions, completion: session.completion)
                continue
            }
            guard let choice = conflictSessions[0].forAll[next.canMerge] else {
                // Straight from one question to the next, never through nil: the sheet then
                // changes its content instead of closing and opening again.
                activeConflict = next
                return
            }
            settle(next, choice)
        }
        activeConflict = nil
    }

    private func settle(_ conflict: PendingConflict, _ choice: ConflictChoice) {
        let action: ConflictAction
        switch choice {
        case .skip, .cancel: action = .skip
        case .replace: action = .replace
        case .keepBoth: action = .keepBoth
        case .merge(let policy): action = .merge(policy)
        case .replaceIfNewer:
            let existing = conflict.existing?.modified ?? .distantPast
            action = conflict.item.modified.timeIntervalSince(existing) > FileOperationService.dateTolerance ? .replace : .skip
        }
        conflictSessions[0].resolutions[conflict.item.id] = action
        conflictSessions[0].conflicts.removeFirst()
    }

    func resolveConflict(_ choice: ConflictChoice, applyToAll: Bool) {
        guard let conflict = activeConflict, !conflictSessions.isEmpty else { return }
        if choice == .cancel {
            conflictSessions.removeFirst()
        } else {
            if applyToAll { conflictSessions[0].forAll[conflict.canMerge] = choice }
            settle(conflict, choice)
        }
        advanceConflicts()
    }

    private func performTransfer(
        items: [FileItem],
        to destination: URL,
        mode: TransferMode,
        resolutions: [FileItem.ID: ConflictAction],
        completion: @escaping () -> Void
    ) {
        guard !items.isEmpty else { completion(); return }
        let verb = mode == .copy ? "Copying" : "Moving"
        let label = items.count == 1 ? items[0].name : "\(items.count) items"
        let op = beginOperation("\(verb) \(label) to \(destination.lastPathComponent)", snapshot: OperationSnapshot())
        ops.transfer(items: items, to: destination, mode: mode, resolutions: resolutions, control: op.control, onProgress: { [weak op] in op?.apply($0) }) { [weak self] pairs in
            if !pairs.isEmpty { Self.record(.transfer(mode: mode, pairs: pairs)) }
            OperationCenter.shared.end(op)
            completion()
        }
    }

    // MARK: Undo/redo of the last operation (⌘Z / ⇧⌘Z)

    /// Static: an operation finishing after its tab was closed is recorded all the same.
    private static func record(_ action: UndoableAction) {
        UndoHistoryStore.shared.record(action)
    }

    func undoLast() { stepHistory(undoing: true) }
    func redoLast() { stepHistory(undoing: false) }

    private func stepHistory(undoing: Bool) {
        let store = UndoHistoryStore.shared
        guard undoing ? store.canUndo : store.canRedo else { return }
        let label = (undoing ? store.history.undoLabel : store.history.redoLabel) ?? ""
        let op = beginOperation("\(undoing ? "Undoing" : "Redoing") \(label)", snapshot: OperationSnapshot())
        let reporter = OperationReporter(control: op.control) { [weak op] snapshot in
            Task { @MainActor in op?.apply(snapshot) }
        }
        store.step(undoing: undoing, reporter: reporter) { [weak self] step in
            let failures = step?.failures ?? []
            op.control.hadFailures = !failures.isEmpty
            OperationCenter.shared.end(op)
            self?.refreshPanesAfterHistoryStep()
            FileOperationService.showErrors(failures, title: undoing ? "Couldn’t Undo Everything" : "Couldn’t Redo Everything")
        }
    }

    /// Both panes, not just the active one: the undone operation may have touched either
    /// of them (F5/F6 work between panes), and the second pane may be looking at the
    /// same folder anyway.
    private func refreshPanesAfterHistoryStep() {
        leftPane.reload()
        rightPane.reload()
    }
}
