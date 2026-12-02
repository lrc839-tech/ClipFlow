import AppKit

/// Bounded, revision-aware polling with delayed-provider retries. Starting or resuming establishes a fresh change-count baseline;
/// it never imports the clipboard that was present before monitoring became active.
///
/// The reported source application is an approximation: NSPasteboard does not expose
/// the copying application's identity, so the frontmost application at capture time is
/// used. App switching and background clipboard writers can defeat this exclusion rule.
/// Synchronous/lazy pasteboard providers can block a read; a hard provider deadline is
/// not claimed. The 64 MiB limit bounds retained data, not a provider's allocation.
@MainActor
public final class ClipboardMonitor {
    public let pollInterval: TimeInterval
    public private(set) var isRunning = false
    /// A copy owns the board but has not supplied any readable entity yet.
    public var hasPendingUnavailableCopy: Bool { pending != nil && pending?.hasCaptured == false }

    public var paused = false {
        didSet {
            guard paused != oldValue else { return }
            // In particular, resuming without a tick during the pause must not archive
            // something that was copied while the user thought monitoring was off.
            establishBaseline()
        }
    }

    public var excludedBundleIDs: Set<String> = []
    public private(set) var suppressedChangeCounts: Set<Int> = []

    private let pasteboard: NSPasteboard
    private let onCapture: (PasteboardSnapshot, String?) -> Void
    private let onDiagnostic: (String) -> Void
    private let sourceBundleIdentifier: () -> String?
    private let maxBytes: Int
    private var observedChangeCount: Int?
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var pending: Pending?
    private var isReading = false
    /// Advances even when the board becomes empty or a copy is excluded. Used
    /// to distinguish a queued shortcut from an intervening copy or clear.
    public private(set) var externalGeneration: UInt64 = 0
    public var onExternalRevision: ((Int) -> Void)?
    /// A complete, unmodified read of a new external generation plus every
    /// advertised type (including board-only aliases). Delivered at most once
    /// per generation, before file materialization or history persistence.
    public var onVerifiedExternalCapture: ((ClipboardBackup, [String]) -> Void)?
    public private(set) var rollbackCandidate: ClipboardBackup?

    public func rememberVerifiedClipboard(_ backup: ClipboardBackup) {
        if pasteboard.changeCount == backup.revision { rollbackCandidate = backup }
    }
    public var onRevisionCapture: ((PasteboardSnapshot, String?, UUID) -> Void)?
    public private(set) var recentCaptures: [[String: String]] = []
    private let clock: () -> TimeInterval
    private struct Pending {
        let count: Int
        let token = UUID()
        let source: String?
        let started: TimeInterval
        var attempts = 0
        var priorItems: [PasteboardItemSnapshot?] = []
        var hasCaptured = false
        var deliveredVerifiedCapture = false
    }
    private static let retryTimes: [TimeInterval] = [0, 0.02, 0.06, 0.15, 0.30, 0.60]


    public init(pasteboard: NSPasteboard = .general,
                onCapture: @escaping (PasteboardSnapshot, String?) -> Void,
                onDiagnostic: @escaping (String) -> Void,
                pollInterval: TimeInterval = 0.05,
                maxBytes: Int = 64 * 1024 * 1024,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                sourceBundleIdentifier: @escaping () -> String? = {
                    NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                }) {
        self.clock = clock
        self.pasteboard = pasteboard
        self.onCapture = onCapture
        self.onDiagnostic = onDiagnostic
        self.pollInterval = pollInterval.isFinite && pollInterval > 0 ? pollInterval : 0.05
        self.maxBytes = max(0, maxBytes)
        self.sourceBundleIdentifier = sourceBundleIdentifier
    }

    deinit {
        timer?.invalidate()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }

    public func start() {
        guard !isRunning else { return }
        establishBaseline()
        isRunning = true
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Capture clipboard changes while monitoring is enabled")
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            // This timer is installed exclusively on RunLoop.main. Process its event
            // synchronously, including during nested runloops, instead of enqueueing
            // an actor Task that may be delayed until the current actor job returns.
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        isRunning = false
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        establishBaseline()
    }

    /// Suppress exactly this self-authored pasteboard revision. A subsequent external
    /// copy, including a copy of identical bytes, has a different change count and is
    /// still eligible. Call synchronously at both claim and completed-write revisions.
    public func suppress(_ changeCount: Int) {
        suppressedChangeCounts.insert(changeCount)
        if rollbackCandidate?.revision != changeCount { rollbackCandidate = nil }
    }

    /// Public for deterministic tests. Production invokes it from the main-runloop timer.
    public func tick() {
        guard isRunning, !isReading else { return }
        // Some system providers service nested run loops while resolving a type.
        // A nested tick must not publish a later revision ahead of this attempt.
        isReading = true
        defer { isReading = false }
        let changeCount = pasteboard.changeCount
        if observedChangeCount != changeCount {
            observedChangeCount = changeCount
            pending = nil
            let own = suppressedChangeCounts.remove(changeCount) != nil
            suppressedChangeCounts = suppressedChangeCounts.filter { $0 > changeCount }
            guard !own else { return }
            externalGeneration &+= 1
            rollbackCandidate = nil
            onExternalRevision?(changeCount)
            guard !paused else { return }
            let source = sourceBundleIdentifier()
            if let source, excludedBundleIDs.contains(source) {
                onDiagnostic("已跳过排除应用的剪贴板变化；来源按前台应用估计。")
                return
            }
            pending = Pending(count: changeCount, source: source, started: clock())
        }
        guard !paused, var attempt = pending else { return }
        guard attempt.attempts < Self.retryTimes.count,
              clock() - attempt.started >= Self.retryTimes[attempt.attempts] else { return }
        attempt.attempts += 1
        do {
            let result = try PasteboardSnapshot.captureAvailable(from: pasteboard, maxBytes: maxBytes)
            guard pasteboard.changeCount == changeCount, pending?.token == attempt.token else { return }
            if !result.needsRetry, result.skipped.isEmpty, !result.sourceItems.isEmpty {
                let verified = ClipboardBackup(revision: changeCount, snapshot: result.snapshot)
                rememberVerifiedClipboard(verified)
                if !attempt.deliveredVerifiedCapture {
                    attempt.deliveredVerifiedCapture = true
                    onVerifiedExternalCapture?(verified, result.advertisedTypes)
                }
            } else {
                rollbackCandidate = nil
            }
            let items = result.retainingPriorItems(attempt.priorItems, maxBytes: maxBytes)
            let changed = items != attempt.priorItems
            attempt.priorItems = items
            let outcome = result.advertisedTypes.isEmpty ? "empty-board" : result.skipped.isEmpty ? "readable" : "partial"
            trace(count: changeCount, types: result.advertisedTypes, outcome: outcome, skipped: result.skipped)
            let readable = items.compactMap { $0 }
            if changed, !readable.isEmpty {
                let raw = PasteboardSnapshot(items: readable)
                // Only resolve image files for a new payload. Re-reading a completed
                // large image on every timer retry can starve keyboard callbacks.
                let snapshot = (try? raw.materializingImageFiles(maxBytes: maxBytes)) ?? raw
                guard pasteboard.changeCount == changeCount, pending?.token == attempt.token else { return }
                if let onRevisionCapture { onRevisionCapture(snapshot, attempt.source, attempt.token) }
                else { onCapture(snapshot, attempt.source) }
                attempt.hasCaptured = true
            }
            if attempt.attempts == Self.retryTimes.count, !attempt.hasCaptured {
                onDiagnostic(result.advertisedTypes.isEmpty
                    ? "系统剪贴板已变为空，⌘V 当前没有可读取的内容。可从历史重新复制；若反复出现，请检查远程软件的共享剪贴板。"
                    : "剪贴板重试后仍无可保存的数据；可能是未兑现的文件承诺、容量上限或访问限制。")
            }
        } catch PasteboardSnapshotError.sensitiveType {
            trace(count: changeCount, types: [], outcome: "secret-rejected", skipped: [:])
            pending = nil
            onDiagnostic("检测到已识别的敏感剪贴板标记，未保存。")
            return
        } catch {
            trace(count: changeCount, types: [], outcome: "read-retry", skipped: [:])
            if attempt.attempts == Self.retryTimes.count { onDiagnostic("剪贴板重试后读取失败，原内容未修改。") }
        }
        guard pending?.token == attempt.token else { return }
        pending = attempt.attempts < Self.retryTimes.count ? attempt : nil
    }

    private func trace(count: Int, types: [String], outcome: String, skipped: [String: String]) {
        // UTI-like names only. Never log clipboard bytes, URLs, titles or text.
        func safe(_ type: String) -> String {
            guard type.count <= 100, type.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return "<non-UTI>" }
            return type
        }
        let entry = ["revision": String(count), "outcome": outcome,
            "types": types.prefix(40).map(safe).joined(separator: ","),
            "skipped": skipped.keys.sorted().prefix(40).map { safe($0) + ":" + skipped[$0]! }.joined(separator: ",")]
        var last = recentCaptures.last ?? [:]
        let repeats = Int(last.removeValue(forKey: "attempts") ?? "") ?? 0
        if last == entry {
            recentCaptures[recentCaptures.count - 1]["attempts"] = String(repeats + 1)
        } else {
            var first = entry
            first["attempts"] = "1"
            recentCaptures.append(first)
        }
        if recentCaptures.count > 30 { recentCaptures.removeFirst(recentCaptures.count - 30) }
    }

    private func establishBaseline() {
        pending = nil
        rollbackCandidate = nil
        externalGeneration &+= 1
        observedChangeCount = pasteboard.changeCount
        suppressedChangeCounts.removeAll()
    }

}
