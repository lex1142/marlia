import Foundation
import Combine

/// The state of one pane: current directory, items, selection, history.
@MainActor
final class PaneViewModel: ObservableObject, Identifiable {
    let id = UUID()

    @Published private(set) var currentURL: URL
    /// What's visible in the pane: the full listing minus the filter string. All three
    /// view modes read exactly this, so filtering works in all of them at once and none
    /// of them knows about it.
    @Published private(set) var items: [FileItem] = []
    /// The full listing as read. Kept apart from `items` because the filter
    /// must clear instantly, without re-reading the disk.
    private var allItems: [FileItem] = []
    /// The virtual "Recents" view (recent files, as in Finder): items come from
    /// RecentsStore rather than currentURL; currentURL doesn't change meanwhile
    /// (the last real folder — so the watcher/session/operations don't break). Any
    /// navigation (clicking a folder, ↑/←, the sidebar, typing a path) leaves the
    /// mode.
    @Published private(set) var recentsMode = false
    @Published var selection = Set<FileItem.ID>()
    @Published var showHidden = false { didSet { isShowingSearchResults ? performSearch() : reload() } }
    @Published var sortOrder: [KeyPathComparator<FileItem>] = [KeyPathComparator(\.name, order: .forward)] {
        didSet {
            applySort()
            rememberSortForCurrentDirectory()
        }
    }
    @Published var viewMode: ViewMode = .list
    @Published private(set) var zoomLevel: CGFloat = 1.0
    @Published var errorMessage: String?

    /// Closing the search (the ×, ⌘F again, clicking the magnifier again — any route)
    /// must reset the query and bring back the normal directory listing, rather than
    /// leaving the previous search's results hanging in model.items after the bar is
    /// gone.
    @Published var isSearchBarVisible = false {
        didSet {
            if oldValue, !isSearchBarVisible {
                cancelSearch()
            }
        }
    }
    @Published var searchQuery = ""
    @Published var useRegexSearch = false

    /// The filter bar is NOT search. Search (above) walks the disk recursively and
    /// replaces the pane's contents with its results; the filter instantly narrows what
    /// has already been read and clears without touching the file system. So they have
    /// separate state and can be open at the same time: the filter narrows search
    /// results just the same.
    @Published var filterQuery = "" { didSet { guard oldValue != filterQuery else { return }; applyFilter() } }
    @Published var isFilterBarVisible = false {
        didSet {
            // Closing the bar clears the filter — otherwise the list would stay
            // trimmed without a single visible sign of why files had "disappeared"
            // from the folder.
            if oldValue, !isFilterBarVisible { filterQuery = "" }
        }
    }

    /// Free space on the current directory's volume. Updated together with the
    /// listing.
    @Published private(set) var freeSpace: Int64?
    /// true while the disk walk itself is running; false again once the results are in items.
    @Published private(set) var isSearching = false

    /// Whether search results are currently shown instead of the directory listing. This
    /// (rather than isSearching, which lives only for the duration of the walk) is what
    /// marks "items holds search results" — it decides whether reload() may overwrite
    /// them.
    var isShowingSearchResults: Bool {
        isSearchBarVisible && !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A request to "start inline rename of this item" from OUTSIDE the view (the
    /// Rename item in the menu bar). Only PaneView can rename — it knows about the
    /// view modes — so this is just a request the view picks up and resets.
    @Published var renameRequest: FileItem.ID?
    @Published var isCreatingFolder = false
    @Published var newFolderName = "New Folder"
    @Published var isCreatingFile = false
    @Published var newFileName = "New File"

    @Published var groupBy: GroupField = .none { didSet { applySort() } }

    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private var watcher: DirectoryWatcher?
    private var watcherDebounceTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    /// The search whose complete results are on screen (folder, query, options).
    private var shownSearch: String?
    private var searchDebounceTask: Task<Void, Never>?

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { currentURL.path != "/" }

    var selectedItems: [FileItem] { items.filter { selection.contains($0.id) } }

    /// Total size of the selection for the status bar. Folders aren't counted: their
    /// real weight needs a subtree walk, which is Get Info's job with its asynchronous
    /// count.
    var selectedSize: Int64 {
        selectedItems.reduce(0) { $0 + ($1.isNavigableFolder && !$1.isFolderSizeCalculated ? 0 : $1.size) }
    }

    /// Selected folders whose size isn't known (Calculate Folder Sizes hasn't reached them).
    var selectionContainsUncountedFolders: Bool {
        selectedItems.contains { $0.isNavigableFolder && !$0.isFolderSizeCalculated }
    }

    // MARK: Folder sizes (Calculate Folder Sizes, ⌥⌘S)

    @Published private(set) var isCalculatingFolderSizes = false
    /// Sizes found in the current folder; kept across reloads (a file appearing must not
    /// wipe them), dropped on navigation.
    private var folderSizes: [URL: Int64] = [:]
    private var folderSizeTask: Task<Void, Never>?

    /// Sizes the selected folders, or every folder shown when no folder is selected — one
    /// after another in the background, each result appearing as soon as it's known.
    func calculateFolderSizes() {
        let selectedFolders = selectedItems.filter(\.isNavigableFolder)
        let targets = (selectedFolders.isEmpty ? items.filter(\.isNavigableFolder) : selectedFolders).map(\.url)
        guard !targets.isEmpty else { return }
        folderSizeTask?.cancel()
        isCalculatingFolderSizes = true
        folderSizeTask = Task { [weak self] in
            for url in targets {
                let job = Task.detached(priority: .utility) {
                    FolderSize.measure(url, isCancelled: { Task.isCancelled })
                }
                let size = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                guard !Task.isCancelled else { return }
                if let size { self?.applyFolderSize(size, for: url) }
            }
            self?.isCalculatingFolderSizes = false
        }
    }

    private func cancelFolderSizes() {
        folderSizeTask?.cancel()
        folderSizeTask = nil
        folderSizes.removeAll()
        if isCalculatingFolderSizes { isCalculatingFolderSizes = false }
    }

    private func applyFolderSize(_ size: Int64, for url: URL) {
        folderSizes[url] = size
        stampFolderSizes(&allItems)
        applySort()   // re-sort (sorting by size now sees it) and refresh the visible slice
    }

    private func stampFolderSizes(_ list: inout [FileItem]) {
        guard !folderSizes.isEmpty else { return }
        for index in list.indices {
            if let size = folderSizes[list[index].url] {
                list[index].size = size
                list[index].isFolderSizeCalculated = true
            }
        }
    }

    // MARK: Select by pattern

    /// What to do with what's already selected when selecting by pattern.
    enum PatternSelectionMode { case replace, add, subtract }

    /// Pattern selection in the style of two-pane managers: `*.jpg`, `report_??.pdf`.
    ///
    /// A pattern without a single wildcard is wrapped in asterisks and works as
    /// "contains": typing `jpg` and getting nothing is exactly the behavior that makes
    /// people stop using such dialogs.
    func selectMatching(pattern: String, mode: PatternSelectionMode = .replace) {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let glob = trimmed.contains("*") || trimmed.contains("?") ? trimmed : "*\(trimmed)*"
        // NSPredicate's LIKE is a glob (* and ?), not a regular expression; we already have
        // regexes in search, and mixing two syntaxes in one field isn't worth it.
        let predicate = NSPredicate(format: "SELF LIKE[c] %@", glob)
        let matched = Set(items.filter { predicate.evaluate(with: $0.name) }.map(\.id))
        guard !matched.isEmpty || mode != .replace else { return }
        switch mode {
        case .replace: selection = matched
        case .add: selection.formUnion(matched)
        case .subtract: selection.subtract(matched)
        }
    }

    /// Inversion works on the visible list: with an active filter, "invert" only
    /// makes sense within what the person can see.
    func invertSelection() {
        selection = Set(items.map(\.id)).subtracting(selection)
    }

    /// Set while the sort is applied not by the user but by restoring from
    /// SortPreferencesStore — otherwise didSet would immediately write it back
    /// to disk.
    private var isApplyingStoredSort = false

    init(url: URL) {
        currentURL = url
        applyStoredSort(for: url)
        reload()
        startWatching()
    }

    /// Applies the sort remembered for this directory. If nothing was remembered for
    /// it, nothing is touched: the pane arrives in such a folder with its current
    /// sort, just as before this memory existed.
    private func applyStoredSort(for url: URL) {
        guard let stored = SortPreferencesStore.shared.sort(for: url) else { return }
        let comparator = stored.field.comparator(ascending: stored.ascending)
        guard sortOrder.first?.keyPath != comparator.keyPath || sortOrder.first?.order != comparator.order else { return }
        isApplyingStoredSort = true
        sortOrder = [comparator]
        isApplyingStoredSort = false
    }

    /// Remembers the chosen sort for the current directory. Not in Recents mode:
    /// currentURL there points to the last real folder, and its sort has nothing to do
    /// with the list of recent files.
    private func rememberSortForCurrentDirectory() {
        guard !isApplyingStoredSort, !recentsMode,
              let field = activeSortField, let order = sortOrder.first?.order else { return }
        SortPreferencesStore.shared.record(field: field, ascending: order == .forward, for: currentURL)
    }

    // MARK: Navigation

    func navigate(to url: URL, recordHistory: Bool = true) {
        // In the virtual "Recents" mode currentURL stays the same (the last real
        // folder), so navigating even to that same folder has to work — hence the gate
        // on recentsMode.
        guard url != currentURL || recentsMode else { return }
        recentsMode = false
        if recordHistory {
            backStack.append(currentURL)
            forwardStack.removeAll()
        }
        currentURL = url
        selection.removeAll()
        cancelFolderSizes()
        // The bar stays open but its text is reset: a filter carried into a new folder
        // would show an almost empty list there for no obvious reason.
        if !filterQuery.isEmpty { filterQuery = "" }
        resetSearchState()
        // The new directory's sort is applied BEFORE reload(), otherwise the
        // list would first render in the old order and then immediately
        // rearrange.
        applyStoredSort(for: url)
        abandonLoading()
        reload()
        // Still being read: the previous folder's files must not stand under the new path.
        if isLoading { showNothingYet() }
        startWatching()
        RecentFolders.shared.record(url)   // Go to Folder's recent list
    }

    func open(_ item: FileItem) {
        if item.isNavigableFolder {
            // resolvingSymlinksInPath is a no-op for ordinary paths; for a symlink (Workspace)
            // without it contentsOfDirectory on currentURL fails with ENOTDIR (see
            // FileItem.init).
            navigate(to: item.url.resolvingSymlinksInPath())
        } else if DiskImageOpener.isDiskImage(item.url) {
            // Like Finder: after mounting, show the disk image's window
            // (DiskImageOpener).
            DiskImageOpener.shared.open(item.url)
            RecentsStore.shared.add(item.url)
        } else {
            NSWorkspace.shared.open(item.url)
            RecentsStore.shared.add(item.url) // "recent files" in the sidebar (see RecentsStore)
        }
    }

    func goUp() {
        guard canGoUp else { return }
        navigate(to: currentURL.deletingLastPathComponent())
    }

    func goBack() {
        guard let url = backStack.popLast() else { return }
        forwardStack.append(currentURL)
        navigate(to: url, recordHistory: false)
    }

    func goForward() {
        guard let url = forwardStack.popLast() else { return }
        backStack.append(currentURL)
        navigate(to: url, recordHistory: false)
    }

    // MARK: Loading

    /// Show the virtual "Recents" view in this pane (from the sidebar). currentURL
    /// isn't touched — it stays the last real folder for leaving the
    /// mode/operations.
    func showRecents() {
        // Columns are built from the currentURL hierarchy — they don't suit a flat list of
        // recents; show it as a List (Icons would be fine too, but List is closer to
        // Finder's Recents).
        if viewMode == .columns { viewMode = .list }
        recentsMode = true
        selection.removeAll()
        resetSearchState()
        watcher = nil // recents aren't tied to a directory — nothing to watch
        abandonLoading()
        reload()
        if isLoading { showNothingYet() }
    }

    /// The folder is taking long to read (a network share, a disk spinning up).
    @Published private(set) var isLoading = false
    private var loadGeneration = 0
    /// A reload asked for while the same folder was still being read: done once, after it.
    /// Without this a hung share would collect one more blocked thread per file event.
    private var needsReload = false
    private var loadingKey: LoadKey?
    private var loadHandlers: [() -> Void] = []
    /// The folder that didn't answer in time last time: don't make the window wait again.
    private var slowFolder: URL?

    private struct LoadKey: Equatable { let url: URL; let hidden: Bool; let recents: Bool }

    private struct Listing {
        var items: [FileItem] = []
        var freeSpace: Int64?
        var error: String?
    }

    /// Runs once the items of the current folder are there: right away for anything local
    /// (see BoundedRead), later for a slow folder — or never, if the user leaves it first.
    func whenLoaded(_ handler: @escaping () -> Void) {
        if isLoading { loadHandlers.append(handler) } else { handler() }
    }

    func reload() {
        // items holds search results — a directory listing would overwrite them.
        // Explicit reasons to reload (a file operation, ⌘R) refresh the results
        // themselves. The background watcher never gets here at all, see
        // scheduleWatcherReload().
        if !recentsMode, isShowingSearchResults { performSearch(); return }
        let key = LoadKey(url: currentURL, hidden: showHidden, recents: recentsMode)
        if isLoading, loadingKey == key { needsReload = true; return }
        loadGeneration += 1
        let generation = loadGeneration
        loadingKey = key
        needsReload = false
        let recents = recentsMode ? RecentsStore.shared.items : nil
        let patience = slowFolder == currentURL ? 0 : BoundedRead.patience
        let listing = BoundedRead.run(patience: patience) {
            recents.map(Self.readRecents) ?? Self.read(key.url, includeHidden: key.hidden)
        } late: { [weak self] listing in
            guard let self, self.loadGeneration == generation else { return }
            self.finishLoading(listing)
        }
        if let listing {
            finishLoading(listing)
        } else {
            slowFolder = currentURL
            if !isLoading { isLoading = true }
        }
    }

    private nonisolated static func read(_ url: URL, includeHidden: Bool) -> Listing {
        do {
            // Not contentsOfDirectory directly: FileItem.contentURLs is the single
            // directory-reading entry point, and Finder's merge of /Applications with
            // /System/Applications lives there (see its comment).
            let urls = try FileItem.contentURLs(in: url, includeHidden: includeHidden)
            return Listing(items: urls.compactMap(FileItem.init), freeSpace: freeSpace(at: url))
        } catch {
            return Listing(error: error.localizedDescription)
        }
    }

    /// Recent files (from the shared RecentsStore), most recent first — without
    /// applySort, to keep that order; vanished ones are dropped.
    private nonisolated static func readRecents(_ urls: [URL]) -> Listing {
        Listing(items: urls.filter { FileManager.default.fileExists(atPath: $0.path) }.compactMap(FileItem.init))
    }

    private func finishLoading(_ listing: Listing) {
        let wasSlow = isLoading
        if isLoading { isLoading = false }
        if !wasSlow, slowFolder == currentURL { slowFolder = nil }
        // De-dup: the recursive FSEvents stream on currentURL often fires for changes
        // deep in the subtree that don't affect the listing itself — then the new items are
        // identical to the current ones, and reassigning @Published items would cause
        // an idle redraw of the whole pane (FileItem's == compares every field:
        // name/size/date/kind). applyFilter skips it. @Published sends objectWillChange even
        // for an equal value, so errorMessage too is reset only if it differs — otherwise
        // every background reload triggered a re-render (an open context menu/submenu
        // flickered).
        if errorMessage != listing.error { errorMessage = listing.error }
        var newItems = listing.items
        if !recentsMode {
            stampFolderSizes(&newItems)
            newItems.sort(by: isBefore)
            if listing.error == nil, freeSpace != listing.freeSpace { freeSpace = listing.freeSpace }
        }
        setLoaded(newItems)
        let handlers = loadHandlers
        loadHandlers = []
        handlers.forEach { $0() }
        if needsReload { reload() }
    }

    /// Drops a read still running: its folder (or mode) is no longer the one on screen.
    private func abandonLoading() {
        loadGeneration += 1
        loadHandlers = []
        needsReload = false
        if isLoading { isLoading = false }
    }

    /// The single door through which a read listing enters the pane. The de-dup moved
    /// here from reload(): what has to be compared is what's actually visible,
    /// otherwise a change in the filtered-out part would trigger an idle redraw.
    private func setLoaded(_ newItems: [FileItem]) {
        allItems = newItems
        applyFilter()
    }

    private func showNothingYet() {
        setLoaded([])
        if errorMessage != nil { errorMessage = nil }
        if freeSpace != nil { freeSpace = nil }
    }

    private func applyFilter() {
        let query = filterQuery.trimmingCharacters(in: .whitespaces)
        let visible = query.isEmpty
            ? allItems
            : allItems.filter { $0.name.localizedCaseInsensitiveContains(query) }
        // The selection is deliberately NOT pruned: items hidden by the filter
        // should come back selected once the filter is cleared. And operations
        // work through selectedItems anyway, which is computed from the visible
        // list.
        if visible != items { items = visible }
    }

    /// volumeAvailableCapacityForImportantUsage is the same number Finder shows: it
    /// accounts for purgeable storage, whereas the "raw" free space is usually
    /// noticeably smaller and disagrees with what the user sees in the system.
    /// It is APFS-only in practice, though: on exFAT/FAT (a USB stick) it reports 0 while
    /// the volume is nearly empty (measured), so 0 falls back to the plain capacity.
    private nonisolated static func freeSpace(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let capacity = values?.volumeAvailableCapacityForImportantUsage
        if capacity ?? 0 == 0, let plain = values?.volumeAvailableCapacity { return Int64(plain) }
        return capacity
    }

    /// "Group By" doesn't draw separate sections with headers (Table can't do that) —
    /// instead the grouping field is inserted as the first comparator before the regular
    /// sort, so items of one group simply end up next to each other.
    private func applySort() {
        allItems.sort(by: isBefore)
        applyFilter()
    }

    /// One ordering for reload (sorting a new listing before the de-dup) and applySort
    /// (re-sorting when sortOrder/groupBy change). Folders always on top, as in Total
    /// Commander; then the grouping field (if any) as the first comparator, then sortOrder.
    private func isBefore(_ a: FileItem, _ b: FileItem) -> Bool {
        if a.isNavigableFolder != b.isNavigableFolder { return a.isNavigableFolder }
        if let groupComparator = groupBy.comparator {
            switch groupComparator.compare(a, b) {
            case .orderedSame: break
            case .orderedAscending: return true
            case .orderedDescending: return false
            }
        }
        for comparator in sortOrder {
            switch comparator.compare(a, b) {
            case .orderedSame: continue
            case .orderedAscending: return true
            case .orderedDescending: return false
            }
        }
        return false
    }

    // MARK: Search (recursive from currentURL, plain substring or regexp)

    /// Live search — called on every searchQuery change. The actual disk walk
    /// (performSearch) starts only after a short pause following the last keystroke,
    /// so a full tree walk doesn't run for every character.
    func scheduleSearch() {
        searchDebounceTask?.cancel()
        guard !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else {
            cancelSearch()
            return
        }
        searchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            performSearch()
        }
    }

    func performSearch() {
        searchDebounceTask?.cancel()
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            cancelSearch()
            return
        }

        var regex: NSRegularExpression?
        if useRegexSearch {
            do {
                regex = try NSRegularExpression(pattern: query, options: [.caseInsensitive])
            } catch {
                errorMessage = "Invalid regular expression: \(error.localizedDescription)"
                return
            }
        }

        searchTask?.cancel()
        abandonLoading()
        isSearching = true
        errorMessage = nil
        let root = currentURL
        let includeHidden = showHidden
        // Repeating the same search (after a file operation, ⌘R) keeps the old results on
        // screen until the new ones are complete, instead of rebuilding the list from zero.
        let signature = "\(root.path)\u{0}\(query)\u{0}\(useRegexSearch)\u{0}\(includeHidden)"
        let isRepeat = signature == shownSearch
        shownSearch = nil

        searchTask = Task {
            var results: [FileItem] = []
            var isFirst = true
            // Results show up while the walk is still running. Cancelling this task ends the
            // stream, which cancels the walk itself (see `search`).
            for await batch in Self.search(in: root, query: query, regex: regex, includeHidden: includeHidden) {
                guard !Task.isCancelled else { return }
                results += batch
                if !isRepeat {
                    setLoaded(results.sorted(by: isBefore))
                    // Results of a different query stay selected otherwise.
                    if isFirst { selection.formIntersection(Set(items.map(\.id))) }
                    isFirst = false
                }
            }
            guard !Task.isCancelled else { return }
            setLoaded(results.sorted(by: isBefore))
            isSearching = false
            shownSearch = signature
        }
    }

    /// Walks the tree in the background, delivering matches in batches: the first as soon as
    /// there is one, then at growing intervals (every batch re-sorts and redraws the list).
    private nonisolated static func search(
        in root: URL, query: String, regex: NSRegularExpression?, includeHidden: Bool
    ) -> AsyncStream<[FileItem]> {
        AsyncStream { continuation in
            let walk = Task.detached(priority: .userInitiated) {
                var batch: [FileItem] = []
                var interval = 0.2
                var lastSent = Date.distantPast
                let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: FileItem.resourceKeys,
                    options: includeHidden ? [] : [.skipsHiddenFiles]
                )
                while !Task.isCancelled {
                    // The enumerator autoreleases a URL per entry; on a whole disk that adds up.
                    let more: Bool = autoreleasepool {
                        guard let url = enumerator?.nextObject() as? URL else { return false }
                        let name = url.lastPathComponent
                        let matches: Bool
                        if let regex {
                            matches = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
                        } else {
                            matches = name.localizedCaseInsensitiveContains(query)
                        }
                        if matches, let item = FileItem(url: url) { batch.append(item) }
                        return true
                    }
                    guard more else { break }
                    if !batch.isEmpty, Date().timeIntervalSince(lastSent) >= interval {
                        continuation.yield(batch)
                        batch = []
                        lastSent = Date()
                        interval = min(2, interval * 1.5)
                    }
                }
                if !batch.isEmpty { continuation.yield(batch) }
                continuation.finish()
            }
            continuation.onTermination = { _ in walk.cancel() }
        }
    }

    /// Close the search and return to the normal directory listing (the "×" button, clearing
    /// the query).
    func cancelSearch() {
        resetSearchState()
        reload()
    }

    /// Resets the search state without a reload — used during navigation, which
    /// calls reload() itself right after anyway.
    private func resetSearchState() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        shownSearch = nil
        searchQuery = ""
    }

    // MARK: Item zoom (⌘+ / ⌘− / ⌘0)

    static let minZoom: CGFloat = 0.6
    static let maxZoom: CGFloat = 2.2
    private static let zoomStep: CGFloat = 0.15

    /// Sort by field — the common entry point for the context menu and the menu
    /// bar.
    func setSort(_ field: SortField) { sortOrder = [field.comparator] }

    /// Which field the pane is currently sorted by (for the menu checkmark); nil if
    /// the sort was set by something non-standard (e.g. a column-header click in the
    /// reverse direction — then the field is the same but the direction differs).
    var activeSortField: SortField? {
        guard let first = sortOrder.first else { return nil }
        return SortField.allCases.first { $0.keyPath == first.keyPath }
    }

    func zoomIn() { zoomLevel = min(zoomLevel + Self.zoomStep, Self.maxZoom) }
    func zoomOut() { zoomLevel = max(zoomLevel - Self.zoomStep, Self.minZoom) }
    func resetZoom() { zoomLevel = 1.0 }

    // MARK: Watching for changes

    private func startWatching() {
        watcherDebounceTask?.cancel()
        watcher = DirectoryWatcher(url: currentURL) { [weak self] in
            Task { @MainActor in self?.scheduleWatcherReload() }
        }
    }

    /// FSEvents arrive in bursts (and recursively — from changes deep in the subtree),
    /// so they're coalesced into a single reload after a short pause, to avoid a full
    /// disk walk on every event. Explicit operations (copy/move/rename/create) call
    /// reload() directly, bypassing the debounce, so their result shows up immediately.
    private func scheduleWatcherReload() {
        // While search results are shown, items aren't touched at all. That was the
        // "results flashed and got reset" bug: the search's recursive walk itself
        // touches files (access metadata), FSEvents fires, and the deferred reload
        // replaced the results with the current directory's listing. Restarting the
        // search from here isn't an option either — its walk would trigger FSEvents
        // again, creating a self-sustaining loop.
        guard !isShowingSearchResults else { return }
        watcherDebounceTask?.cancel()
        watcherDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }
}

/// The pane's sort field. It lives here rather than privately in PaneView because
/// there's one source and two call sites: the pane's context menu and View ▸ Sort By in
/// the menu bar (while the enum was private to the view, the sort couldn't be moved
/// into the menu bar). A String rawValue because the sort field is also saved to disk
/// (see SortPreferencesStore): the numeric order of the cases won't do for that, it
/// would shift with any reordering.
enum SortField: String, CaseIterable {
    case name, modified, created, lastOpened, dateAdded, size, kind, tags

    var label: String {
        switch self {
        case .name: return "Name"
        case .modified: return "Date Modified"
        case .created: return "Date Created"
        case .lastOpened: return "Date Last Opened"
        case .dateAdded: return "Date Added"
        case .size: return "Size"
        case .kind: return "Kind"
        case .tags: return "Tags"
        }
    }

    var keyPath: PartialKeyPath<FileItem> {
        switch self {
        case .name: return \FileItem.name
        case .modified: return \FileItem.modified
        case .created: return \FileItem.created
        case .lastOpened: return \FileItem.lastOpened
        case .dateAdded: return \FileItem.dateAdded
        case .size: return \FileItem.size
        case .kind: return \FileItem.kind
        case .tags: return \FileItem.tagsDisplay
        }
    }

    /// The default direction matches habitual behavior: name/kind/tags —
    /// alphabetical, size — largest first, dates — most recent first.
    var defaultAscending: Bool {
        switch self {
        case .name, .kind, .tags: return true
        case .size, .modified, .created, .lastOpened, .dateAdded: return false
        }
    }

    var comparator: KeyPathComparator<FileItem> { comparator(ascending: defaultAscending) }

    /// The direction is set explicitly: it's chosen not only by the menu (where it's the
    /// default) but also by a column-header click in List mode, which can invert the
    /// order — and a directory's remembered sort has to be able to reproduce that too.
    func comparator(ascending: Bool) -> KeyPathComparator<FileItem> {
        let order: SortOrder = ascending ? .forward : .reverse
        switch self {
        case .name: return KeyPathComparator(\FileItem.name, order: order)
        case .kind: return KeyPathComparator(\FileItem.kind, order: order)
        case .tags: return KeyPathComparator(\FileItem.tagsDisplay, order: order)
        case .size: return KeyPathComparator(\FileItem.size, order: order)
        case .modified: return KeyPathComparator(\FileItem.modified, order: order)
        case .created: return KeyPathComparator(\FileItem.created, order: order)
        case .lastOpened: return KeyPathComparator(\FileItem.lastOpened, order: order)
        case .dateAdded: return KeyPathComparator(\FileItem.dateAdded, order: order)
        }
    }
}

/// The "Group By" field — doesn't show separate sections, just clusters items of one
/// group next to each other (see the comment in applySort()).
enum GroupField: String, CaseIterable {
    case none, kind, size, modified

    var label: String {
        switch self {
        case .none: return "None"
        case .kind: return "Kind"
        case .size: return "Size"
        case .modified: return "Date Modified"
        }
    }

    var comparator: KeyPathComparator<FileItem>? {
        switch self {
        case .none: return nil
        case .kind: return KeyPathComparator(\FileItem.kind, order: .forward)
        case .size: return KeyPathComparator(\FileItem.size, order: .forward)
        case .modified: return KeyPathComparator(\FileItem.modified, order: .reverse)
        }
    }
}

import AppKit
