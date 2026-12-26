import SwiftUI

/// A short guide to the app's features, opened from the Help menu (⌘?).
struct HelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Marlia User Guide")
                    .font(.largeTitle.bold())

                section("Windows & Tabs") {
                    bullet("⌘T or the “+” button — open a new tab. Tabs share one title bar, like Safari.")
                    bullet("⌘W — close the current tab/window.")
                    bullet("Open tabs, their folders, and view modes are remembered between launches.")
                    bullet("⇧⌘T — reopen the tab you just closed, with both panes as they were.")
                }

                section("Command Palette") {
                    bullet("⇧⌘P — type a few letters of any menu command and press Return: “nf” finds New Folder, “sort size” finds View ▸ Sort By ▸ Size. Your own commands are there too.")
                }

                section("Two Panes") {
                    bullet("Each window has a left and right pane; the active one is marked with a colored bar on top.")
                    bullet("Click anywhere in a pane (or an item in it) to make it active.")
                    bullet("⌘← / ⌘→ — open the selected folder (or the current one) in the left / right pane.")
                    bullet("⇧F2 — Compare Folders: each pane selects what the other one lacks or has an older copy of.")
                    bullet("⌥⇧F2 — Synchronize Folders: compares the two folders recursively and lists every difference with what will happen (→, ←, skip, Trash). Both ways or one way, optionally deleting extras; nothing changes until you press Synchronize, and replaced or deleted files go to the Trash.")
                }

                section("Browsing") {
                    bullet("◀ ▶ — back/forward, ▲ — up one level, Delete/Backspace — also goes up one level.")
                    bullet("Click empty space in the path bar to type a path directly (supports “~”). Return to go, Esc to cancel.")
                    bullet("Click a / between two folders in the path to list the folders next to it and jump sideways. In a narrow pane the middle of the path folds into “…”, a menu of the hidden folders.")
                    bullet("⇧⌘G — Go to Folder: type a path (Tab completes it) or pick one of the recently visited folders.")
                    bullet("Sidebar: AirDrop, Favorites (★ button in the path bar, or right-click a folder; drag to reorder), and mounted Drives (⏏ to eject).")
                }

                section("View Modes") {
                    bullet("List, Icons, Columns — switch via the segmented control next to the path.")
                    bullet("List view: click a column header to sort by it, click again to reverse order.")
                    bullet("Icons view shows real thumbnails for images and video.")
                    bullet("Columns view (Finder-style): a single click on a folder selects it and previews its contents in the column to the right, without entering it. Double-click, Return, or → to go inside; ← to go back to the parent column. ↑/↓ move within a column.")
                    bullet("⌘+ / ⌘− / ⌘0 — zoom items in/out/reset, independently per pane, in any view mode.")
                }

                section("Selecting Files") {
                    bullet("Click an item to select it, ⌘A to select everything in the current folder.")
                    bullet("⌘-click to add/remove an item, ⇧-click to extend a range.")
                    bullet("Icons and Columns views: drag over empty space to draw a selection rectangle over multiple items; in Columns you can also drag across rows to select a range.")
                }

                section("File Operations") {
                    bullet("⌘C / ⌘X / ⌘V — copy / cut / paste (interoperates with Finder's clipboard).")
                    bullet("⇧⌘C / ⇧⌘X — Add to Clipboard / Add to Cut: gather files from several folders, then paste them all with one ⌘V. The status bar shows how many are collected.")
                    bullet("F5 — copy selection to the other pane, F6 — move it to the other pane.")
                    bullet("⌘⌫ — move to Trash, ⌥⌘⌫ — delete immediately (cannot be undone).")
                    bullet("⌘D — duplicate, ⇧⌘N — new folder, ⌥⇧⌘N — new file.")
                    bullet("Rename: click the name of an already-selected item (Return/double-click opens files and enters folders instead).")
                    bullet("Drag and drop files between panes, tabs, separate windows, and Finder.")
                    bullet("If a name already exists at the destination, a dialog shows both items with size and date and offers Replace, Replace If Newer, Skip or Keep Both; “Do the same” answers for the rest. Cancel stops before anything is transferred.")
                    bullet("Two folders with the same name can be merged: files that exist in only one of them are kept, and you choose what happens to those that exist in both.")
                    bullet("Longer operations show their progress in the corner of every window and on the Dock icon: size and files done, speed, and time left. Pause and Cancel work in the middle of a file; a cancelled copy leaves nothing unfinished behind, and a file it was replacing stays.")
                    bullet("Closing the last window or quitting during an operation asks whether to finish it first or stop it. If Marlia is in the background, a notification tells when a long operation is done.")
                    bullet("Copying to a FAT/exFAT flash drive or camera card doesn’t leave hidden “._” files next to your files (apps and installers keep theirs, so Gatekeeper still checks them).")
                    bullet("⌥⌘S — Calculate Folder Sizes: sizes the selected folders, or all of them, shown in the Size column with a bar for each item's share.")
                    bullet("⌥⌘L — Largest Files: the biggest files anywhere under the current folder; Return or double-click shows one in the pane.")
                    bullet("⌥⌘R — Rename Multiple: a pattern with a counter (#), the old name (*), and file details: [Date] [Time] taken, [Track] [Artist] [Title] [Album]; change case and lowercase extensions; live preview.")
                }

                section("Undo & Redo") {
                    bullet("⌘Z — undo the last operation, ⇧⌘Z — redo it, up to 50 steps, across all windows and tabs.")
                    bullet("Covers copy, move, rename, trash, and new folder. Permanent delete is not undoable.")
                    bullet("The history survives quitting the app. Undoing a copy or a new item moves it to the Trash rather than deleting it.")
                    bullet("Undoing a move to another disk copies the files back, with the same progress, Pause and Cancel.")
                }

                section("Your Own Commands") {
                    bullet("Settings ▸ Commands: add shell scripts with a name and an optional shortcut; they appear in the Commands menu and in the palette.")
                    bullet("A script gets the selected items as \"$@\" and $MARLIA_DIR, $MARLIA_OTHER_DIR, $MARLIA_SELECTION, $MARLIA_FILE. It runs in the active pane’s folder, in a zsh login shell.")
                    bullet("Running commands appear with the other operations, where you can pause or cancel them (including whatever the script started).")
                }

                section("Tabs & Windows") {
                    bullet("File ▸ Tab Sets ▸ Save Tabs as Set… — keep the current window's tabs (both panes' folders in each) under a name; pick the set later to open it as a new window.")
                }

                section("Info") {
                    bullet("The info panel previews the selected file itself — text, code, PDF, images, audio, video.")
                    bullet("⌘I — Get Info, with Permissions: read/write/execute checkboxes for owner, group and everyone, and Apply to Enclosed Items for folders.")
                }

                section("Search") {
                    bullet("⌘F — show the search bar for the active pane.")
                    bullet("Searches recursively from the current folder and shows matches as they are found. Toggle “.*” to match a regular expression instead of plain text.")
                }

                section("Workspaces") {
                    bullet("A place in the sidebar to gather files and folders from anywhere without moving or copying them — only a reference is kept.")
                    bullet("Add items via right-click → Add to Workspace, the ⇧⌘↩ shortcut, or by dragging files onto the Workspaces section in the sidebar.")
                    bullet("You can have multiple workspaces; right-click one to Rename or Delete it (deleting only removes the references, never the original files).")
                    bullet("Removing an item from a workspace (e.g. moving it to Trash from inside) only removes the reference — the original file is untouched.")
                    bullet("Opening a folder that was added to a workspace navigates to its real location, leaving the workspace.")
                }

                section("Sharing & Tools") {
                    bullet("Right-click a file → AirDrop…, or use the AirDrop entry in the sidebar, to send files to nearby devices.")
                    bullet("Right-click → Open Terminal Here to open Terminal.app in that folder.")
                }

                section("Updates") {
                    bullet("Marlia ▸ Check for Updates… looks for a new version. Settings ▸ General can do it once a day; it’s off until you turn it on. Nothing is downloaded or installed by itself.")
                }

                section("Keyboard Shortcuts") {
                    shortcutTable
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 620, height: 560)
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.title3.bold())
            content()
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•")
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.body)
    }

    private var shortcutTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
            shortcutRow("⌘T", "New tab")
            shortcutRow("⌘W", "Close tab/window")
            shortcutRow("⌘C / ⌘X / ⌘V", "Copy / Cut / Paste")
            shortcutRow("⌘A", "Select all")
            shortcutRow("⌘D", "Duplicate")
            shortcutRow("Tab", "Switch active pane (two-pane mode)")
            shortcutRow("⇧⌘↩", "Add selection to Workspace")
            shortcutRow("F5 / F6", "Copy / Move to other pane")
            shortcutRow("⌘⌫ / ⌥⌘⌫", "Trash / Delete immediately")
            shortcutRow("⇧⌘N / ⌥⇧⌘N", "New folder / New file")
            shortcutRow("⌘R", "Refresh")
            shortcutRow("⌘F", "Find")
            shortcutRow("⌘Z / ⇧⌘Z", "Undo / Redo")
            shortcutRow("⌘+ / ⌘− / ⌘0", "Zoom in / out / reset")
            shortcutRow("Delete / ⌫", "Go up one level")
            shortcutRow("Space", "Quick Look preview")
            shortcutRow("⇧⌘P", "Command palette")
            shortcutRow("⇧⌘G", "Go to Folder")
            shortcutRow("⇧⌘T", "Reopen closed tab")
            shortcutRow("⌘← / ⌘→", "Open in left / right pane")
            shortcutRow("⇧F2", "Compare folders")
            shortcutRow("⌥⌘S", "Calculate folder sizes")
        }
    }

    private func shortcutRow(_ keys: String, _ action: String) -> some View {
        GridRow {
            Text(keys).font(.system(.body, design: .monospaced))
            Text(action)
        }
    }
}
