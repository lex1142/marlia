import AppKit
import SwiftUI

/// Tells about a new version. It only tells: the download page opens in the browser, nothing
/// is downloaded or installed (that would need a Developer ID to be safe).
///
/// The app promises to go to the network only when asked, so the daily check is off until the
/// user turns it on: a question on the second launch, or Settings ▸ General. The request is a
/// plain GET of the public release info from GitHub and carries nothing about the user.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    struct Release: Equatable {
        let version: String
        let page: URL
        let notes: String
    }

    enum CheckError: LocalizedError {
        case badAnswer(Int)
        case unreadable
        var errorDescription: String? {
            switch self {
            case .badAnswer(403), .badAnswer(429): return "GitHub is limiting requests from this network. Try again in an hour."
            case .badAnswer(let code): return "GitHub answered with an error (\(code))."
            case .unreadable: return "The answer from GitHub couldn’t be read."
            }
        }
    }

    private enum Key {
        static let automatic = "Marlia.Updates.Automatic"
        static let asked = "Marlia.Updates.Asked"
        static let lastCheck = "Marlia.Updates.LastCheck"
        static let skipped = "Marlia.Updates.SkippedVersion"
        static let launchedBefore = "Marlia.LaunchedBefore"
    }

    private nonisolated static let endpoint = URL(string: "https://api.github.com/repos/lex1142/marlia/releases/latest")!
    private static let interval: TimeInterval = 24 * 60 * 60
    private let defaults = UserDefaults.standard
    private var timer: Timer?

    @Published var checksAutomatically: Bool {
        didSet {
            defaults.set(checksAutomatically, forKey: Key.automatic)
            defaults.set(true, forKey: Key.asked)
            if checksAutomatically, !oldValue { checkIfDue() }
        }
    }
    @Published private(set) var isChecking = false
    @Published private(set) var lastCheck: Date?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private init() {
        checksAutomatically = defaults.bool(forKey: Key.automatic)
        lastCheck = defaults.object(forKey: Key.lastCheck) as? Date
    }

    /// Called once the windows are up.
    func start() {
        // An app that stays open for weeks should notice too.
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { _ in
            Task { @MainActor in UpdateChecker.shared.checkIfDue() }
        }
        guard defaults.bool(forKey: Key.launchedBefore) else {
            defaults.set(true, forKey: Key.launchedBefore)
            return
        }
        if defaults.bool(forKey: Key.asked) {
            checkIfDue()
        } else {
            // After the window has settled. A sheet, so it doesn't block the app.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.askPermission() }
        }
    }

    private func askPermission() {
        guard !defaults.bool(forKey: Key.asked),
              let window = AppStateRegistry.activeState?.window, window.isVisible, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Check for new versions once a day?"
        alert.informativeText = "Marlia asks GitHub for the number of the latest release. GitHub sees your IP address, as with any website; nothing else is sent. You can change this in Settings ▸ General."
        alert.addButton(withTitle: "Check Daily")
        alert.addButton(withTitle: "Don’t Check")
        alert.beginSheetModal(for: window) { [weak self] answer in
            self?.checksAutomatically = answer == .alertFirstButtonReturn
        }
    }

    private func checkIfDue() {
        guard checksAutomatically, Date().timeIntervalSince(lastCheck ?? .distantPast) >= Self.interval else { return }
        check(userInitiated: false)
    }

    /// A check by hand always answers; an automatic one speaks up only about a new version the
    /// user hasn't skipped, and stays silent offline.
    func check(userInitiated: Bool) {
        guard !isChecking else { return }
        isChecking = true
        Task {
            let result: Result<Release, Error>
            do { result = .success(try await Self.fetchLatest()) } catch { result = .failure(error) }
            isChecking = false
            switch result {
            case .success(let release):
                lastCheck = Date()
                defaults.set(lastCheck, forKey: Key.lastCheck)
                if Self.isNewer(release.version, than: Self.currentVersion) {
                    if userInitiated || defaults.string(forKey: Key.skipped) != release.version { announce(release) }
                } else if userInitiated {
                    show("You have the latest version", "Marlia \(Self.currentVersion) is up to date.")
                }
            case .failure(let error):
                if userInitiated { show("Couldn’t check for updates", error.localizedDescription) }
            }
        }
    }

    private func announce(_ release: Release) {
        let alert = NSAlert()
        alert.messageText = "Marlia \(release.version) is available"
        alert.informativeText = "You have \(Self.currentVersion)."
        if !release.notes.isEmpty {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
            if let view = scroll.documentView as? NSTextView {
                view.isEditable = false
                view.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                view.textContainerInset = NSSize(width: 4, height: 6)
                view.string = release.notes
            }
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: "Open Download Page")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")
        present(alert) { [defaults] answer in
            switch answer {
            case .alertFirstButtonReturn: NSWorkspace.shared.open(release.page)
            case .alertThirdButtonReturn: defaults.set(release.version, forKey: Key.skipped)
            default: break
            }
        }
    }

    private func show(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        present(alert) { _ in }
    }

    /// As a sheet where possible: a panel popping up over someone's work must not block it.
    private func present(_ alert: NSAlert, _ completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = NSApp.keyWindow ?? AppStateRegistry.activeState?.window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            OperationCenter.shared.report(alert, then: completion)
        }
    }

    // MARK: The answer from GitHub

    nonisolated static func fetchLatest() async throws -> Release {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Without this the header would name the exact macOS version.
        request.setValue("Marlia", forHTTPHeaderField: "User-Agent")
        // Ephemeral: no cookies, no cache on disk.
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw CheckError.badAnswer(status) }
        guard let release = parse(data) else { throw CheckError.unreadable }
        return release
    }

    nonisolated static func parse(_ data: Data) -> Release? {
        struct Answer: Decodable { let tag_name: String; let html_url: String; let body: String? }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data),
              let page = URL(string: answer.html_url),
              // Only ever open this project's own pages.
              page.scheme == "https", page.host == "github.com", page.path.hasPrefix("/lex1142/marlia/") else { return nil }
        let version = answer.tag_name.hasPrefix("v") ? String(answer.tag_name.dropFirst()) : answer.tag_name
        guard numbers(version) != nil else { return nil }
        return Release(version: version, page: page, notes: whatsNew(answer.body ?? ""))
    }

    /// The release text starts with installation notes; what's of interest here starts at the
    /// first "New"/"Fixed" heading. Markdown marks are dropped, the text is shown plain.
    nonisolated static func whatsNew(_ body: String) -> String {
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let start = lines.firstIndex { ["### New", "### Fixed"].contains($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        return lines[start...].map { line in
            var line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            if line.hasPrefix("### ") { line = String(line.dropFirst(4)) }
            if line.hasPrefix("- ") { line = "• " + line.dropFirst(2) }
            return line
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return parts.isEmpty || parts.contains(nil) ? nil : parts.compactMap { $0 }
    }

    /// Compared number by number: 1.10 is newer than 1.9, and 1.5 equals 1.5.0.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = numbers(candidate), let b = numbers(current) else { return false }
        for index in 0..<max(a.count, b.count) {
            let (x, y) = (index < a.count ? a[index] : 0, index < b.count ? b[index] : 0)
            if x != y { return x > y }
        }
        return false
    }
}

/// Settings ▸ General.
struct GeneralSettingsView: View {
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Updates").font(.headline)
            Toggle("Check for new versions once a day", isOn: $updates.checksAutomatically)
            Text("Marlia asks GitHub for the number of the latest release. GitHub sees your IP address; nothing else is sent. New versions are never installed by themselves.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Check Now") { updates.check(userInitiated: true) }
                    .disabled(updates.isChecking)
                if updates.isChecking { ProgressView().controlSize(.small) }
                Text("Version \(UpdateChecker.currentVersion)"
                     + (updates.lastCheck.map { ", last checked \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
