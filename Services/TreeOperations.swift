import Foundation

/// Measuring, copying and deleting a file or a whole folder with progress inside it.
///
/// `FileManager.copyItem`/`removeItem` report nothing until they return, so one 50 GB folder
/// was a single step. copyfile(3) underneath does have a callback: for every entry and, while
/// data is being copied, after every megabyte. The callback is also where a copy pauses and
/// stops, so both take effect in the middle of a file. Deleting walks the tree itself.
///
/// Foundation only, so a scratchpad script can exercise it on real volumes.
enum TreeOperations {

    struct Failure: LocalizedError {
        let code: Int32
        /// The entry inside the copied folder that failed; nil when it's the item itself.
        let entry: String?
        var errorDescription: String? {
            let reason: String
            switch code {
            case ENOSPC, EDQUOT: reason = "There isn’t enough free space on the disk."
            case EACCES, EPERM: reason = "You don’t have permission."
            case EROFS: reason = "The disk is read-only."
            case EEXIST: reason = "An item with this name already exists."
            case EFBIG: reason = "The file is too large for the disk’s format."
            default: reason = String(cString: strerror(code))
            }
            return entry.map { "“\($0)” — \(reason)" } ?? reason
        }
    }

    // MARK: Measuring

    /// Files (everything that isn't a folder) and their logical size, symlinks not followed.
    /// Unreadable subfolders are skipped: the copy itself will report them.
    /// nil when cancelled. `countsBytes: false` leaves the size at 0.
    static func measure(_ url: URL, countsBytes: Bool = true, reporter: OperationReporter) -> (files: Int, bytes: Int64)? {
        var files = 0
        var bytes: Int64 = 0
        var visited = 0
        guard let path = strdup(url.path) else { return (0, 0) }
        defer { free(path) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let walk = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return (0, 0) }
        defer { fts_close(walk) }
        while let entry = fts_read(walk) {
            visited += 1
            if visited % 256 == 0, !reporter.checkpoint() { return nil }
            switch Int32(entry.pointee.fts_info) {
            case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                let size = countsBytes && Int32(entry.pointee.fts_info) == FTS_F ? Int64(entry.pointee.fts_statp.pointee.st_size) : 0
                files += 1
                bytes += size
                reporter.addToTotal(files: 1, bytes: size)
            default:
                break
            }
        }
        return (files, bytes)
    }

    // MARK: Copying

    private final class CopyContext {
        let reporter: OperationReporter
        let skipsSetAside: Bool
        /// Until the volume says it can't clone (not APFS, or the copy goes to another one).
        var tryCloning = true
        /// Symlinks already copied by copyLinks.
        var copiedLinks: Set<String> = []
        var cancelled = false
        var failedPath: String?
        var failedCode: Int32 = 0
        init(_ reporter: OperationReporter, skipsSetAside: Bool) {
            self.reporter = reporter
            self.skipsSetAside = skipsSetAside
        }
    }

    private static let copyCallback: copyfile_callback_t = { what, stage, state, source, destination, raw in
        // Read first: anything below may overwrite it.
        let code = errno
        guard let raw else { return COPYFILE_CONTINUE }
        let context = Unmanaged<CopyContext>.fromOpaque(raw).takeUnretainedValue()
        if stage == COPYFILE_ERR {
            context.failedCode = code
            context.failedPath = source.map { String(cString: $0) }
            return COPYFILE_QUIT
        }
        guard context.reporter.checkpoint() else {
            context.cancelled = true
            return COPYFILE_QUIT
        }
        if context.skipsSetAside, stage == COPYFILE_START, what == COPYFILE_RECURSE_FILE || what == COPYFILE_RECURSE_DIR,
           let source, (String(cString: source) as NSString).lastPathComponent.hasPrefix(setAsidePrefix) {
            return COPYFILE_SKIP
        }
        if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            context.reporter.fileProgress(copied: Int64(copied))
        } else if what == COPYFILE_RECURSE_DIR_CLEANUP, stage == COPYFILE_START, let source, let destination {
            return copyLinks(in: String(cString: source), to: String(cString: destination), context) ? COPYFILE_CONTINUE : COPYFILE_QUIT
        } else if what == COPYFILE_RECURSE_FILE, let source {
            if stage == COPYFILE_START {
                if context.copiedLinks.contains(String(cString: source)) { return COPYFILE_SKIP }
                context.reporter.startFile((String(cString: source) as NSString).lastPathComponent)
                if context.tryCloning, let destination, isRegularFile(source) {
                    if clonefile(source, destination, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0 {
                        // No COPYFILE_FINISH follows a skipped file, so it's counted here.
                        context.reporter.finishFile(size: regularFileSize(source))
                        return COPYFILE_SKIP
                    }
                    if errno == ENOTSUP || errno == EXDEV { context.tryCloning = false }
                }
            } else {
                context.reporter.finishFile(size: regularFileSize(source))
            }
        }
        return COPYFILE_CONTINUE
    }

    /// Copies the symlinks lying directly in a folder, just before copyfile gives the finished
    /// folder its final dates and permissions. Left to itself copyfile creates all symlinks at
    /// the very end, which resets the dates of their folders and fails in read-only ones.
    private static func copyLinks(in source: String, to destination: String, _ context: CopyContext) -> Bool {
        guard let folder = opendir(source) else { return true }   // reported by copyfile itself
        defer { closedir(folder) }
        while let entry = readdir(folder) {
            guard entry.pointee.d_type == UInt8(DT_LNK) else { continue }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let link = source + "/" + name
            context.reporter.startFile(name)
            let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
            guard copyfile(link, destination + "/" + name, nil, flags) == 0 else {
                context.failedCode = errno
                context.failedPath = link
                return false
            }
            context.copiedLinks.insert(link)
            context.reporter.finishFile(size: 0)
        }
        return true
    }

    private static let copyFlags = copyfile_flags_t(
        COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_EXCL | COPYFILE_NOFOLLOW | COPYFILE_DATA_SPARSE)

    /// Copies `source` to `destination`, which must not exist (EEXIST otherwise, nothing
    /// touched). Same result as `FileManager.copyItem`, APFS clones included. If it fails or
    /// is cancelled, whatever was written is removed. Throws CancellationError on cancel.
    /// `skipsSetAside`: when a folder is copied into itself, an item `replacing` has set aside
    /// lies inside the source and must not end up in the copy.
    static func copy(_ source: URL, to destination: URL, skipsSetAside: Bool = false, reporter: OperationReporter) throws {
        // copyfile would copy *into* an existing folder, so this check isn't optional.
        guard !exists(destination) else { throw Failure(code: EEXIST, entry: nil) }
        guard let state = copyfile_state_alloc() else { throw Failure(code: ENOMEM, entry: nil) }
        defer { copyfile_state_free(state) }
        let context = CopyContext(reporter, skipsSetAside: skipsSetAside)
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(copyCallback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())

        // Not COPYFILE_CLONE: a recursive clone fails on folders without write permission
        // (EACCES for everything inside), which a plain recursive copy handles. The callback
        // clones the files one by one instead.
        let result = withExtendedLifetime(context) {
            copyfile(source.path, destination.path, state, copyFlags)
        }
        let code = context.failedCode != 0 ? context.failedCode : errno
        if result == 0 { return }

        let failedInside = context.failedPath.flatMap { $0 == source.path ? nil : $0 }
        // Somebody else took the name after the check above: that item isn't ours to remove.
        if !(code == EEXIST && failedInside == nil && !context.cancelled) { discard(destination) }
        if context.cancelled { throw CancellationError() }
        // A volume that rejects one of copyfile's operations: let FileManager try its own
        // way, without progress inside the item.
        if code == ENOTSUP || code == EINVAL {
            do {
                try FileManager.default.copyItem(at: source, to: destination)
                return
            } catch {
                discard(destination)
                throw error
            }
        }
        let entry = failedInside.map { path in
            path.hasPrefix(source.path + "/") ? String(path.dropFirst(source.path.count + 1)) : path
        }
        throw Failure(code: code, entry: entry)
    }

    /// Removes an item this code made or set aside. It may already carry the source's "locked"
    /// flags and "everyone deny delete" (Documents, Desktop and other home folders have it).
    private static func discard(_ url: URL) {
        guard exists(url) else { return }
        if (try? FileManager.default.removeItem(at: url)) == nil {
            makeDeletable(url, strippingACLs: true)
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Deleting

    /// Deletes for good, stopping at the first failure. Never follows symlinks and never
    /// enters another volume mounted inside. What was deleted before a cancel stays deleted
    /// (CancellationError). removefile(3) would do the same, but Swift can't import it.
    static func remove(_ url: URL, reporter: OperationReporter) throws {
        guard let path = strdup(url.path) else { throw Failure(code: ENOMEM, entry: nil) }
        defer { free(path) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let walk = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw Failure(code: errno, entry: nil)
        }
        defer { fts_close(walk) }
        while let entry = fts_read(walk) {
            guard reporter.checkpoint() else { throw CancellationError() }
            let target = entry.pointee.fts_accpath!
            func failure(_ code: Int32) -> Failure {
                let full = String(cString: entry.pointee.fts_path)
                return Failure(code: code, entry: full.hasPrefix(url.path + "/") ? String(full.dropFirst(url.path.count + 1)) : nil)
            }
            switch Int32(entry.pointee.fts_info) {
            case FTS_D:
                continue   // deleted on the way back, once it's empty
            case FTS_DP:
                if rmdir(target) != 0 { throw failure(errno) }
            case FTS_DNR, FTS_ERR, FTS_NS:
                throw failure(entry.pointee.fts_errno)
            default:
                reporter.startFile((String(cString: target) as NSString).lastPathComponent)
                if unlink(target) != 0 { throw failure(errno) }
                reporter.finishFile(size: 0)
            }
        }
    }

    /// Removes obstacles to deletion across the whole subtree: user-immutable/append-only
    /// flags and missing owner write permission (directories also need +x, otherwise they
    /// can't be entered to delete their contents). Symlinks are skipped — the link itself
    /// is deleted and its target must not be touched (important for Workspaces). Called
    /// only after a delete has failed once, so ordinary deletes aren't affected.
    ///
    /// `strippingACLs` is for our own unfinished copies only: on the user's items a "deny
    /// delete" entry is protection (it's what keeps ~/Documents in place) and is respected.
    static func makeDeletable(_ url: URL, strippingACLs: Bool = false) {
        let fm = FileManager.default
        func unlock(_ fileURL: URL, isDir: Bool) {
            if strippingACLs, isDir || isRegularFile(fileURL.path), let empty = acl_init(1) {
                acl_set_file(fileURL.path, ACL_TYPE_EXTENDED, empty)
                acl_free(UnsafeMutableRawPointer(empty))
            }
            try? fm.setAttributes([
                .immutable: false,
                .appendOnly: false,
                .posixPermissions: NSNumber(value: isDir ? 0o700 : 0o600),
            ], ofItemAtPath: fileURL.path)
        }
        let rootValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues?.isSymbolicLink != true else { return }
        unlock(url, isDir: rootValues?.isDirectory ?? false)
        guard rootValues?.isDirectory == true,
              let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
        for case let child as URL in enumerator {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            unlock(child, isDir: values?.isDirectory ?? false)
        }
    }

    // MARK: Replacing

    private static let setAsidePrefix = ".marlia-replaced-"

    /// Runs `body`, which creates a new item at `url`, with the item already there set aside:
    /// in the Trash or, on a volume without one (network shares, some flash drives), under a
    /// temporary name next to it, deleted only once `body` succeeded. If `body` fails or is
    /// cancelled, the old item goes back where it was — a stopped copy must not cost the user
    /// the file it was about to replace.
    static func replacing(_ url: URL, _ body: () throws -> Void) throws {
        let fm = FileManager.default
        var trashed: NSURL?
        let aside: URL
        var isInTrash = true
        do {
            try fm.trashItem(at: url, resultingItemURL: &trashed)
            guard let location = trashed as URL? else { try body(); return }
            aside = location
        } catch {
            aside = url.deletingLastPathComponent().appendingPathComponent(setAsidePrefix + UUID().uuidString)
            try fm.moveItem(at: url, to: aside)
            isInTrash = false
        }
        do {
            try body()
        } catch {
            if !exists(url) { try? fm.moveItem(at: aside, to: url) }
            throw error
        }
        if !isInTrash { discard(aside) }
    }

    // MARK: Helpers

    /// True for a dangling symlink too, unlike FileManager.fileExists.
    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func isRegularFile(_ path: UnsafePointer<CChar>) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private static func regularFileSize(_ path: UnsafePointer<CChar>) -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return 0 }
        return Int64(info.st_size)
    }
}
