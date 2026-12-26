import Foundation

/// How far a file operation has got. Built on the worker thread by OperationReporter and
/// handed to the HUD as a plain value.
struct OperationSnapshot {
    enum Phase {
        /// Queued: DiskOperationQueue already runs its maximum of operations.
        case waiting
        /// Walking the trees to learn how much there is to do (the totals are still growing).
        case preparing
        case running
        /// A move to another volume: the copy is done, the originals are being deleted.
        case removingOriginals
    }

    var phase: Phase = .waiting
    var filesDone = 0
    var filesTotal = 0
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0
    /// The file being worked on right now.
    var currentName = ""
    var time: TimeInterval = 0

    /// A file costs time beyond its bytes (create, metadata, close). Without this share, ten
    /// thousand tiny files next to one video would sit at "0%" for most of the operation.
    static let bytesPerFile: Double = 256 * 1024

    /// What the bar and the time estimate are based on. For operations that move no data
    /// (delete, trash, a rename within a volume) the byte totals are 0 and only files count.
    var workDone: Double { Double(bytesDone) + Double(filesDone) * Self.bytesPerFile }
    var workTotal: Double { Double(bytesTotal) + Double(filesTotal) * Self.bytesPerFile }

    var fraction: Double { workTotal > 0 ? min(1, workDone / workTotal) : 0 }
}

/// Speed and remaining time over a sliding window, so the numbers follow a change of pace
/// without jumping at every file.
struct OperationRate {
    private struct Sample { let time: TimeInterval; let work: Double; let bytes: Int64 }
    private var samples: [Sample] = []
    private let window: TimeInterval = 8
    /// Below this the numbers are noise (cache bursts, the first file).
    private let minimumSpan: TimeInterval = 1.5

    mutating func add(_ snapshot: OperationSnapshot) {
        samples.append(Sample(time: snapshot.time, work: snapshot.workDone, bytes: snapshot.bytesDone))
        while samples.count > 2, samples[1].time <= snapshot.time - window { samples.removeFirst() }
    }

    /// After a pause: the time spent paused must not count as slowness.
    mutating func reset() { samples.removeAll() }

    private func perSecond(_ value: (Sample) -> Double) -> Double? {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= minimumSpan else { return nil }
        let rate = (value(last) - value(first)) / (last.time - first.time)
        return rate > 0 ? rate : nil
    }

    var bytesPerSecond: Double? { perSecond { Double($0.bytes) } }

    func secondsLeft(_ snapshot: OperationSnapshot) -> TimeInterval? {
        guard let rate = perSecond({ $0.work }) else { return nil }
        return max(0, snapshot.workTotal - snapshot.workDone) / rate
    }

    /// Rounded on purpose: a countdown by the second promises accuracy it doesn't have.
    static func describe(secondsLeft seconds: TimeInterval) -> String {
        if seconds < 5 { return "A few seconds left" }
        if seconds < 55 { return "About \(Int((seconds / 5).rounded(.up)) * 5) sec left" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "About \(max(1, minutes)) min left" }
        if minutes < 24 * 60 {
            let rest = minutes % 60
            return "About \(minutes / 60) h" + (rest > 0 ? " \(rest) min" : "") + " left"
        }
        return "More than a day left"
    }
}

/// The worker-thread side of an operation's progress: counts files and bytes, publishes
/// snapshots at most ten times a second, and is where the operation pauses or learns it was
/// cancelled. Used only from the one thread that runs the operation, hence no locking.
///
/// Foundation only, like TreeOperations, so a scratchpad script can exercise both.
final class OperationReporter {
    let control: OperationControl
    private let publish: (OperationSnapshot) -> Void
    private(set) var snapshot = OperationSnapshot()
    private var lastPublished: TimeInterval = 0
    /// Bytes of the files already finished; the file in progress is added on top.
    private var finishedBytes: Int64 = 0

    init(control: OperationControl, publish: @escaping (OperationSnapshot) -> Void) {
        self.control = control
        self.publish = publish
    }

    /// Blocks while paused; false means "cancelled, stop".
    func checkpoint() -> Bool {
        control.waitWhilePaused()
        return !control.isCancelled
    }

    func setPhase(_ phase: OperationSnapshot.Phase) {
        snapshot.phase = phase
        send(force: true)
    }

    // Preparing

    func addToTotal(files: Int, bytes: Int64) {
        snapshot.filesTotal += files
        snapshot.bytesTotal += bytes
        send()
    }

    // Running

    func startFile(_ name: String) {
        snapshot.currentName = name
        send()
    }

    func fileProgress(copied: Int64) {
        snapshot.bytesDone = finishedBytes + copied
        send()
    }

    func finishFile(size: Int64) {
        finishedBytes += size
        snapshot.bytesDone = finishedBytes
        snapshot.filesDone += 1
        send()
    }

    /// Pins the counters to what was measured for the items handled so far: a failed item, or
    /// a folder that changed after it was measured, must not shift the rest of the bar.
    func settle(files: Int, bytes: Int64) {
        finishedBytes = bytes
        snapshot.bytesDone = bytes
        snapshot.filesDone = files
        send()
    }

    /// The end of the operation: what the throttling held back.
    func finish() { send(force: true) }

    private func send(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastPublished >= 0.1 else { return }
        lastPublished = now
        snapshot.time = now
        publish(snapshot)
    }
}
