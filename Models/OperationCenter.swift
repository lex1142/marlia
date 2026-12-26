import AppKit
import SwiftUI
import UserNotifications

/// Every file operation running in the app, whichever window or tab started it.
///
/// The list used to belong to the window (AppState), so closing the tab hid the progress of a
/// copy that was still running, and nothing could tell whether the app may quit. Now each
/// window shows this one list, quitting asks here first (AppDelegate.applicationShouldTerminate),
/// and the Dock icon carries the overall progress.
@MainActor
final class OperationCenter: ObservableObject {
    static let shared = OperationCenter()

    /// Operations with a row in the HUD.
    @Published private(set) var visible: [OperationProgress] = []
    /// All of them, including those too young to be shown.
    private(set) var running: [OperationProgress] = []
    private var idleHandlers: [() -> Void] = []
    private var dockTimer: Timer?

    var isBusy: Bool { !running.isEmpty }

    @discardableResult
    func begin(_ title: String, snapshot: OperationSnapshot? = nil, control: OperationControl = OperationControl(),
               isInterruptible: Bool = true) -> OperationProgress {
        let op = OperationProgress(title: title, snapshot: snapshot, control: control, isInterruptible: isInterruptible)
        running.append(op)
        // Shown after a moment: trashing a file or an APFS clone is over sooner than that,
        // and a panel flashing up on every ⌘⌫ would only distract.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, self.running.contains(where: { $0 === op }) else { return }
            self.visible.append(op)
            self.startDockTimer()
        }
        return op
    }

    func end(_ op: OperationProgress) {
        guard running.contains(where: { $0 === op }) else { return }
        running.removeAll { $0 === op }
        if visible.contains(where: { $0 === op }) { visible.removeAll { $0 === op } }
        FinishNotifier.operationEnded(op)
        guard running.isEmpty else { return }
        stopDockTimer()
        runIdleHandlers()
    }

    /// On the next turn: the caller is still in its completion, which records the undo entry
    /// and reports errors — quitting before that would lose them.
    private func runIdleHandlers() {
        guard !idleHandlers.isEmpty else { return }
        DispatchQueue.main.async {
            guard self.running.isEmpty, self.openReports == 0 else { return }   // called again later
            let handlers = self.idleHandlers
            self.idleHandlers = []
            handlers.forEach { $0() }
        }
    }

    /// Alerts about what went wrong, waiting to be read. "Finish, Then Quit" waits for them:
    /// otherwise the app would be gone before saying that something wasn't copied.
    private var openReports = 0

    /// Shows an alert from an operation's completion. Not with a plain `runModal()`: completions
    /// run as blocks of the main queue, and a modal loop started inside one keeps the queue from
    /// running anything else — every other operation's progress and completion would hang until
    /// the alert is dismissed.
    func report(_ alert: NSAlert, then completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void = { _ in }) {
        openReports += 1
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                let answer = alert.runModal()
                self.openReports -= 1
                completion(answer)
                if self.running.isEmpty { self.runIdleHandlers() }
            }
        }
    }

    /// Runs once nothing is running anymore (right away if that's already so).
    func whenIdle(_ handler: @escaping () -> Void) {
        if isBusy || openReports > 0 { idleHandlers.append(handler) } else { handler() }
    }

    func forgetIdleHandlers() { idleHandlers = [] }

    func resumeAll() { running.filter(\.isPaused).forEach { $0.togglePause() } }
    func cancelAll() { running.filter(\.isInterruptible).forEach { $0.cancel() } }

    // MARK: Dock

    private func startDockTimer() {
        guard dockTimer == nil else { return }
        updateDock()
        // .common: keep going while a menu is open or a window is being resized.
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in OperationCenter.shared.updateDock() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dockTimer = timer
    }

    private func stopDockTimer() {
        dockTimer?.invalidate()
        dockTimer = nil
        DockProgress.show(nil)
    }

    private func updateDock() {
        guard dockTimer != nil || !visible.isEmpty else { return }
        // Operations without a known total (compressing, scripts) have nothing to add.
        let known = visible.filter { !$0.isIndeterminate }
        DockProgress.show(known.isEmpty ? nil : known.map(\.fractionCompleted).reduce(0, +) / Double(known.count))
    }
}

/// A progress bar over the app's Dock icon, the way Safari and Finder show theirs.
@MainActor
enum DockProgress {
    private final class TileView: NSView {
        var fraction: Double = 0
        override func draw(_ dirtyRect: NSRect) {
            NSApp.applicationIconImage?.draw(in: bounds)
            let track = NSRect(x: bounds.width * 0.1, y: bounds.height * 0.08, width: bounds.width * 0.8, height: bounds.height * 0.1)
            func bar(_ rect: NSRect, _ color: NSColor) {
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            }
            bar(track, NSColor.black.withAlphaComponent(0.6))
            var fill = track.insetBy(dx: 2, dy: 2)
            fill.size.width = max(fill.height, fill.width * fraction)
            bar(fill, .white)
        }
    }

    private static var view: TileView?

    static func show(_ fraction: Double?) {
        let tile = NSApp.dockTile
        guard let fraction else {
            guard view != nil else { return }
            view = nil
            tile.contentView = nil
            tile.display()
            return
        }
        let current = view ?? TileView(frame: NSRect(origin: .zero, size: tile.size))
        if view == nil {
            view = current
            tile.contentView = current
        }
        current.fraction = fraction
        tile.display()
    }
}

/// "Copying 3 items to Backup — finished", when a long operation ends while the user is in
/// another app. In Marlia itself the HUD row disappearing says the same.
@MainActor
enum FinishNotifier {
    private static let minimumDuration: TimeInterval = 10

    static func operationEnded(_ op: OperationProgress) {
        guard !NSApp.isActive, !op.isCancelled, Date().timeIntervalSince(op.startedAt) >= minimumDuration else { return }
        // UNUserNotificationCenter traps in a process that isn't an app bundle.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = op.control.hadFailures ? "Finished with Errors" : "Finished"
        content.body = op.title
        let request = UNNotificationRequest(identifier: op.id.uuidString, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        // Asks the first time it's needed, not at launch.
        center.requestAuthorization(options: [.alert]) { granted, _ in
            if granted {
                center.add(request)
            } else {
                DispatchQueue.main.async { NSApp.requestUserAttention(.informationalRequest) }
            }
        }
    }
}
