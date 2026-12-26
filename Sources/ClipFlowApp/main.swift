import AppKit
import ApplicationServices
import ServiceManagement
import ClipFlowCore

@MainActor
final class ClipFlowDelegate: NSObject, NSApplicationDelegate {
    struct ClipboardIntent {
        let revision: Int
        let externalGeneration: UInt64
    }
    enum Action {
        case capture(PasteboardSnapshot, String?, UUID)
        case paste(HistoryRecord?, Int, pid_t, UInt64, Int, ClipboardIntent)
        case reload
        case manage(String, UUID?, ClipboardIntent?)
    }
    private let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ClipFlow")
    private var store: HistoryStore?
    private let hotkeys = HotKeyService()
    private let pasteService = TextPasteService()
    private let imagePreviews = HistoryImagePreviews()
    private var menuThumbnails: [UUID: NSImage] = [:]
    private var completedThumbnails = Set<UUID>()
    private var loadingThumbnails = Set<UUID>()
    private lazy var takeover = HotKeyTakeover(settings: HotKeySettings.load(from: .standard), register: { [unowned self] scheme in self.hotkeys.register(scheme: scheme) }, release: { [unowned self] in self.hotkeys.unregister() })
    private var activationObserver: NSObjectProtocol?
    private var lastExternalBundleID: String?
    private var lastExternalName = ""
    private var lastExternalApplication: NSRunningApplication?
    private var registrations: [HotKeyRegistration] = []
    private var records: [HistoryRecord] = []
    private var slotRecords: [HistoryRecord?] = Array(repeating: nil, count: 12)
    private var fixedSlots = ShortcutSlots()
    private let floating = FloatingHistoryPanel()
    private let screenshot = ScreenshotController()
    private var recognitionPrepared = false
    private let floatingHotkey = FloatingToggleHotKey()
    private var historyLimit = UserDefaults.standard.integer(forKey:"historyLimit")
    private var richImageMode = UserDefaults.standard.object(forKey:"richImageMode") as? Bool ?? true
    private var richPasteCache: [String:PasteboardSnapshot] = [:]
    private lazy var loginLaunch = LoginLaunchController(defaults: .standard, state: {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        default: return .notFound
        }
    }, register: { try SMAppService.mainApp.register() }, unregister: { try SMAppService.mainApp.unregister() })
    private var statusItem: NSStatusItem!
    private var window: NSWindow!
    private var browser: HistoryBrowser!
    private var theme = ClipTheme.load()
    private var browserIDs: [UUID?] = []
    private var monitor: ClipboardMonitor!
    private var ready = false
    private var lastDiagnostic = "正在恢复历史…"
    private var events: [[String: Any]] = []
    private var savedCopies = 0
    private var pendingCaptures: [UUID: HistoryRecord] = [:]
    private var captureAliases: [UUID: UUID] = [:]
    private var preparedCache: [UUID: (source: String, snapshot: PasteboardSnapshot)] = [:]
    private var captureRevision = 0
    private var identityCache: [UUID: (fingerprint: String, identity: String)] = [:]
    private var lastClipboardWrite: (revision: Int, at: TimeInterval)?
    private lazy var imageRepeat = ImageRepeatController(
        allowsRecovery: { [weak self] in
            guard let self else { return false }
            return self.ready && !self.quitting && !self.monitor.paused && self.takeover.settings.enabled
                && self.takeover.inputReady && self.repeatImagesEnabled
        },
        isExcluded: { [weak self] id in
            guard let self else { return true }
            return self.takeover.settings.excludedBundleIDs.contains { $0.caseInsensitiveCompare(id) == .orderedSame }
                || self.monitor.excludedBundleIDs.contains { $0.caseInsensitiveCompare(id) == .orderedSame }
        },
        onClaim: { [weak self] revision in self?.ownClipboard(revision) },
        onRestored: { [weak self] verified in
            self?.monitor.rememberVerifiedClipboard(verified)
            self?.diagnostic("已为本次 ⌘V 补回刚才的图片。")
        },
        onUnavailable: { [weak self] in self?.diagnostic("当前无法为 ⌘V 补回图片，可用原图片的快捷槽再次粘贴。") })
    private var repeatImagesEnabled = UserDefaults.standard.object(forKey: "repeatEmptyImage.v1") as? Bool ?? true
    private var externalClipboardChanges = 0
    private var awaitingPermissionReturn = false
    private var quitting = false
    private var clipboardMode = UserDefaults.standard.bool(forKey: "clipboardTextMode")
    private var clipboardWait = max(150, UserDefaults.standard.integer(forKey: "clipboardWaitMilliseconds"))
    private let autoCompleteImages = true
    private var pendingImageIDs = Set<UUID>()
    private var imageFailures: [UUID: String] = [:]
    private lazy var imageActions = SerialTaskQueue<UUID> { [weak self] id in await self?.completeImages(id) }
    private lazy var pasteActions = SerialTaskQueue<Action> { [weak self] action in await self?.execute(action) }
    private lazy var actions = SerialTaskQueue<Action> { [weak self] action in await self?.execute(action) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "复制"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(showWindow)
        statusItem.button?.toolTip = "打开「Mac 复制工具」设置"
        // Legacy closure unused: revision callbacks distinguish delayed updates
        // from independent copies without blocking paste on durable disk commits.
        monitor = ClipboardMonitor(onCapture: { _, _ in }, onDiagnostic: { [weak self] message in self?.diagnostic(message) })
        monitor.onRevisionCapture = { [weak self] snapshot, source, token in self?.receiveCapture(snapshot, source, token) }
        monitor.onVerifiedExternalCapture = { [weak self] captured, types in
            self?.imageRepeat.didCaptureExternal(captured, advertisedTypes: types)
        }
        monitor.onExternalRevision = { [weak self] _ in
            guard let self, let last = self.lastClipboardWrite else { return }
            // Empty and excluded boards also supersede an earlier selection.
            if ProcessInfo.processInfo.systemUptime - last.at <= 10 {
                self.externalClipboardChanges += 1
            }
            self.lastClipboardWrite = nil
        }
        monitor.excludedBundleIDs = Set(UserDefaults.standard.stringArray(forKey: "excludedBundleIDs") ?? [])
        monitor.paused = UserDefaults.standard.bool(forKey: "monitorPaused")
        floatingHotkey.onToggle = { [weak self] in self?.toggleFloating() }
        floatingHotkey.register()
        screenshot.onCopy = { [weak self] in self?.monitor?.tick() }
        screenshot.start()
        Task { [weak self] in
            let prepared = await Screenshot.prepareRecognition()
            self?.recognitionPrepared = prepared
            self?.writeReport()
        }
        floating.loadImagePreview = { [weak self] id in
            guard let self, let store = self.store,
                  let preview = try? await self.imagePreviews.images(id: id, store: store, size: 2400).first else { return nil }
            return NSImage(data: preview.png)
        }
        floating.onSelect = { [weak self] id, slot in
            guard let self, let record = self.slotRecords[slot - 1], record.id == id else { return }
            self.enqueuePaste(slot, clickedRecord: record)
        }
        loginLaunch.start()
        makeWindow()
        hotkeys.onPress = { [weak self] slot in self?.enqueuePaste(slot) }
        refreshHotKeys()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.monitor.tick(); self?.refreshHotKeys() }
        }
        buildApplicationMenu()
        updateMenu()
        do {
            store = try HistoryStore(directory: directory)
            browser.store = store
            actions.enqueue(.reload)
        } catch { diagnostic("无法打开历史存储：\(error.localizedDescription)") }
    }

    private func remapFixedSlots(_ aliases: [UUID: UUID]) {
        for (slot, id) in fixedSlots.bindings.sorted(by: { $0.key < $1.key }) {
            if let target = aliases[id] { fixedSlots.bind(target, to: slot) }
        }
    }

    private func receiveCapture(_ snapshot: PasteboardSnapshot, _ source: String?, _ token: UUID) {
        captureRevision += 1
        let identity = snapshot.contentIdentity
        let same = records.first { identityOf($0) == identity }
        let id = same?.id ?? token
        let record = HistoryRecord(id: id, fingerprint: snapshot.fingerprint, copiedAt: Date(), sourceBundleID: source, snapshot: snapshot)
        pendingCaptures[token] = record
        identityCache[id] = (snapshot.fingerprint, identity)
        var newest = [record] + records.filter { $0.id != id && identityOf($0) != identity }
        var seen = Set<UUID>()
        newest = newest.filter { seen.insert($0.id).inserted }
        let lookup = Dictionary(uniqueKeysWithValues: newest.map { ($0.id, $0) })
        slotRecords = fixedSlots.resolve(newest: newest.map(\.id)).map { $0.flatMap { lookup[$0] } }
        records = slotRecords.compactMap { $0 }
        actions.enqueue(.capture(snapshot, source, token))
        updateMenu()
    }

    private func identityOf(_ record: HistoryRecord) -> String {
        if let cached = identityCache[record.id], cached.fingerprint == record.fingerprint { return cached.identity }
        let identity = record.snapshot.contentIdentity
        identityCache[record.id] = (record.fingerprint, identity)
        if identityCache.count > 96 { identityCache = identityCache.filter { id, _ in records.contains(where: { $0.id == id }) } }
        return identity
    }

    private func ownClipboard(_ count: Int) {
        monitor.suppress(count)
        lastClipboardWrite = (count, ProcessInfo.processInfo.systemUptime)
    }

    private func clipboardIntent() -> ClipboardIntent {
        monitor.tick()
        return .init(revision: NSPasteboard.general.changeCount, externalGeneration: monitor.externalGeneration)
    }

    private func currentRevision(for intent: ClipboardIntent) throws -> Int {
        let current = clipboardIntent()
        guard current.externalGeneration == intent.externalGeneration,
              current.revision == intent.revision || lastClipboardWrite?.revision == current.revision
        else { throw TextPasteError.clipboardChanged }
        return current.revision
    }

    private func copyToClipboard(_ record: HistoryRecord, intent: ClipboardIntent) async throws {
        let snapshot = try ClipboardMaterializer.prepare(await snapshotForPaste(record))
        _ = try currentRevision(for: intent)
        let written = try ClipboardMaterializer.write(snapshot, to: .general, previous: monitor.rollbackCandidate,
                                                     onChange: { self.ownClipboard($0) })
        let verified = ClipboardBackup(revision: written, snapshot: snapshot)
        monitor.rememberVerifiedClipboard(verified)
        imageRepeat.select(verified)
    }

    private func execute(_ action: Action) async {
        switch action {
        case .reload:
            guard let store else { return }
            do {
                fixedSlots = try ShortcutSlots.load(from: .standard)
                let aliases = try await store.consolidateDuplicates(protecting: Set(fixedSlots.bindings.values))
                remapFixedSlots(aliases)
                try fixedSlots.save(to: .standard)
                if ![0,100,500,1000,5000].contains(historyLimit) { historyLimit=0 }
                try await store.enforceLimit(historyLimit,protecting:Set(fixedSlots.bindings.values),backup:true)
                try await refreshRecords()
                ready = true
                for record in records where RichTextImageCompletion.canComplete(record.snapshot) {
                    if try await store.preparedSnapshot(id:record.id) == nil { enqueueImages(record.id) }
                }
                if !quitting { monitor.start() }
                diagnostic("历史已恢复。复制新内容后可用配置的12个全局快捷键。启动时剪贴板不重复导入。")
            } catch { ready = false; monitor.stop(); diagnostic("历史校验失败，已保留数据并停止收录：\(error.localizedDescription)") }
        case let .capture(snapshot, source, token):
            guard let store else { return }
            do {
                // Only replace a row created by THIS copy operation. An initial
                // plain fallback may have deduplicated against an older record;
                // a later rich-format upgrade must not overwrite that older row.
                let replace = captureAliases[token] == token ? token : nil
                let record = try await store.record(snapshot: snapshot, sourceBundleID: source, captureID: token, replacingID: replace)
                captureAliases[token] = record.id
                if token != record.id { remapFixedSlots([token: record.id]); try fixedSlots.save(to: .standard) }
                if pendingCaptures[token]?.fingerprint == snapshot.fingerprint { pendingCaptures[token] = nil }
                if captureAliases.count > 128 { captureAliases = captureAliases.filter { pendingCaptures[$0.key] != nil || $0.key == token } }
                try await store.enforceLimit(historyLimit,protecting:Set(fixedSlots.bindings.values))
                savedCopies += 1
                if autoCompleteImages && RichTextImageCompletion.canComplete(snapshot) { enqueueImages(record.id) }
            } catch { diagnostic("本次复制未保存成功，请保留原内容：\(error.localizedDescription)"); return }
            do {
                try await refreshRecords()
                lastDiagnostic = "已保存复制内容；粘贴不会改变顺序。"
                updateMenu(); writeReport()
            } catch {
                ready = false; monitor.stop()
                diagnostic("复制已提交，但历史重新校验失败；已暂停粘贴与收录，避免使用过时槽位：\(error.localizedDescription)")
            }
        case let .manage(command, id, intent):
            guard let store else { return }
            do {
                switch command {
                case let value where value.hasPrefix("historyLimit:"):
                    if let cap=Int(value.dropFirst(13)), [0,100,500,1000,5000].contains(cap) {
                        try await store.enforceLimit(cap,protecting:Set(fixedSlots.bindings.values),backup:true)
                        historyLimit=cap; UserDefaults.standard.set(cap,forKey:"historyLimit")
                    }
                case "fixCurrent":
                    if let id, let index=slotRecords.firstIndex(where:{$0?.id == id}) {
                        fixedSlots.bind(id,to:index+1); try fixedSlots.save(to:.standard)
                    }
                case "richEditable", "richImage":
                    richImageMode = command == "richImage"
                    UserDefaults.standard.set(richImageMode,forKey:"richImageMode")
                case "repeatImageToggle":
                    repeatImagesEnabled.toggle()
                    UserDefaults.standard.set(repeatImagesEnabled, forKey: "repeatEmptyImage.v1")
                    imageRepeat.reset()
                case "floatToggle": toggleFloating()
                case "pin":
                    if let id, let intent, let record = try await store.load(limit: 1, id: id).first {
                        try await copyToClipboard(record, intent: intent)
                        try await store.moveToFront(id: id)
                    }
                case "delete": imageRepeat.reset(); if let id { try await store.delete(id: id); fixedSlots.remove(id); try fixedSlots.save(to: .standard) }
                case "copy":
                    if let id, let intent, let record = try await store.load(limit: 1, id: id).first {
                        try await copyToClipboard(record, intent: intent)
                    }
                case "launchToggle": loginLaunch.apply(!loginLaunch.desiredEnabled)
                case "launchManage":
                    if loginLaunch.desiredEnabled && loginLaunch.state != .enabled {
                        loginLaunch.apply(true)
                    }
                    SMAppService.openSystemSettingsLoginItems()
                case "launchRetry": loginLaunch.apply(loginLaunch.desiredEnabled)
                case "launchSettings": SMAppService.openSystemSettingsLoginItems()
                case let value where value.hasPrefix("fixSlot:"):
                    if let id, let slot = Int(value.dropFirst(8)), (1...12).contains(slot),
                       try await store.load(limit: 1, id: id).first != nil {
                        fixedSlots.bind(id, to: slot); try fixedSlots.save(to: .standard)
                    }
                case let value where value.hasPrefix("unfixSlot:"):
                    if let slot = Int(value.dropFirst(10)), (1...12).contains(slot) {
                        fixedSlots.bind(nil, to: slot); try fixedSlots.save(to: .standard)
                    }
                case "pause": togglePause()
                case "permissions": openPermissions()
                case "direct": selectDirect()
                case "clipboard": selectClipboard()
                case "wait150", "wait300", "wait500":
                    clipboardWait = Int(command.dropFirst(4)) ?? 150
                    UserDefaults.standard.set(clipboardWait, forKey: "clipboardWaitMilliseconds")
                case "storage": openStorage()
                case "stats": showStats()
                case "reload": reload()
                case "quit": quit(); return
                default: return
                }
                try await refreshRecords()
                updateMenu(); writeReport()
                browser.refresh()
                browser.notify(command == "copy" ? "已复制，可到目标应用粘贴。" : command == "pin" ? "已移到第一条并同步到 Command+V，新复制内容会排到它前面。" : "设置已更新。")
            } catch { diagnostic(error.localizedDescription); browser.notify(error.localizedDescription) }
        case let .paste(selectedRecord, slot, pid, receivedAt, revision, intent):
            guard takeover.shouldCapture, revision == takeover.revision else { diagnostic("接管状态或前台应用已变化，已取消排队粘贴。"); return }
            guard ready else { diagnostic("历史尚未安全加载，未发送粘贴。", beep: true); return }
            guard let record = selectedRecord else { diagnostic("第 \(slot) 条暂无记录，未发送输入。", beep: true); return }
            // The shortcut freezes the visible slot immediately. Disk durability
            // and paste consumption run in independent serial queues.
            monitor.tick()
            var event: [String: Any] = ["slot": slot, "recordID": record.id.uuidString,
                                        "targetPID": pid, "receivedAtNs": receivedAt]
            do {
                let prepared = try await snapshotForPaste(record)
                let expected = try currentRevision(for: intent)
                var verifiedSelection: ClipboardBackup?
                imageRepeat.reset()
                let outcome = try await pasteService.paste(snapshot: prepared, targetPID: pid,
                                                           clipboardMode: clipboardMode,
                                                           waitMilliseconds: clipboardWait,
                                                           restoreClipboard: false, synchronizeClipboard: true,
                                                           expectedClipboardChangeCount: expected,
                                                           previousClipboard: monitor.rollbackCandidate,
                                                           onVerifiedClipboard: {
                                                               self.monitor.rememberVerifiedClipboard($0)
                                                               verifiedSelection = $0
                                                           },
                                                           shouldContinue: { self.takeover.shouldCapture && revision == self.takeover.revision && !self.quitting },
                                                           onBoardChange: { [weak self] count in self?.ownClipboard(count) })
                if let verifiedSelection { imageRepeat.select(verifiedSelection) }
                event["state"] = "posted-unconfirmed"; event["path"] = outcome.path
                event["restoreSkippedForNewCopy"] = outcome.restoreSkipped
                lastDiagnostic = outcome.restoreSkipped ? "已发送；检测到新复制，保留了新剪贴板。目标消费未确认。" : "已发送，目标接收未自动确认；系统剪贴板路径保留所选历史，历史顺序未改动。"
            } catch {
                event["state"] = "failed"; event["reason"] = error.localizedDescription
                lastDiagnostic = "粘贴失败：\(error.localizedDescription)"
                NSSound.beep()
            }
            event["finishedAtNs"] = DispatchTime.now().uptimeNanoseconds
            events.append(event)
            if events.count > 100 { events.removeFirst(events.count - 100) }
            updateMenu(); writeReport()
        }
    }

    private func refreshRecords() async throws {
        guard let store else { return }
        let refreshVersion = captureRevision
        var loaded: [UUID: HistoryRecord] = [:]
        for id in Set(fixedSlots.bindings.values) {
            if let record = try await store.load(limit: 1, id: id).first { loaded[id] = record }
            else { fixedSlots.remove(id); try fixedSlots.save(to: .standard) }
        }
        let pending = pendingCaptures.values.sorted { $0.copiedAt > $1.copiedAt }
        for record in pending { loaded[record.id] = record }
        let identities = Set(pending.map { identityOf($0) })
        // Compare metadata in SQLite, then materialize only selected slots. Do
        // not read 36 large image payloads on every copy just to filter identity.
        let diskIDs = try await store.newestIDs(limit: 24, excludingContentKeys: identities)
        let newest = pending.map(\.id) + diskIDs
        let ids = fixedSlots.resolve(newest: newest)
        for id in Set(ids.compactMap { $0 }) where loaded[id] == nil {
            if let record = try await store.load(limit: 1, id: id).first { loaded[id] = record }
        }
        guard refreshVersion == captureRevision else { return }
        slotRecords = ids.map { $0.flatMap { loaded[$0] } }
        records = slotRecords.compactMap { $0 }
        let keep = Set(records.map(\.id))
        preparedCache = preparedCache.filter { keep.contains($0.key) }
        for record in records where RichTextImageCompletion.canComplete(record.snapshot) {
            if let prepared = try await store.preparedSnapshot(id: record.id) { preparedCache[record.id] = (record.fingerprint, prepared) }
        }
    }

    private func snapshotForPaste(_ record: HistoryRecord) async throws -> PasteboardSnapshot {
        // An older row opened from search can have persisted images even though
        // it is no longer in the twelve-slot memory cache.
        var prepared: PasteboardSnapshot?
        if let cached = preparedCache[record.id], cached.source == record.fingerprint {
            prepared = cached.snapshot
        } else if RichTextImageCompletion.canComplete(record.snapshot), let store {
            prepared = try await store.preparedSnapshot(id: record.id, sourceFingerprint: record.fingerprint)
        }
        if let prepared {
            if richImageMode, prepared.contentKind == "rich", prepared.items.first?.representations[NSPasteboard.PasteboardType.rtfd.rawValue] != nil {
                if let cached=richPasteCache[prepared.fingerprint] { return cached }
                let rendered=try RichPasteCompatibility.imageSnapshot(prepared)
                if richPasteCache.count >= 2 { richPasteCache.removeAll() }
                richPasteCache[prepared.fingerprint]=rendered; return rendered
            }
            return prepared
        }
        if pendingImageIDs.contains(record.id) { throw ImageCompletionPendingError() }
        if RichTextImageCompletion.canComplete(record.snapshot) {
            if let failure = imageFailures[record.id] { throw ImageCompletionUnavailableError(message:failure) }
            enqueueImages(record.id)
            throw ImageCompletionPendingError()
        }
        return record.snapshot
    }

    private func enqueueImages(_ id: UUID) {
        guard !quitting, !pendingImageIDs.contains(id) else { return }
        guard pendingImageIDs.count < 8 else { diagnostic("图片补全队列已满，原记录已保存，请稍后重新复制原图文。"); return }
        pendingImageIDs.insert(id); imageFailures[id] = nil
        imageActions.enqueue(id)
        updateMenu(); browser.refresh()
    }

    private func completeImages(_ id: UUID) async {
        defer { pendingImageIDs.remove(id); updateMenu(); browser.refresh(); writeReport() }
        guard !quitting, let store else { return }
        do {
            guard let record = try await store.load(limit: 1, id: id).first,
                  try await store.preparedSnapshot(id: id) == nil else { return }
            diagnostic("正在后台补全钉钉图片，文字复制和其他记录粘贴可继续使用。")
            let completed = try await RichTextImageCompletion.complete(record.snapshot)
            guard !quitting else { return }
            if try await store.savePreparedSnapshot(id: id, sourceFingerprint: record.fingerprint, result: completed) {
                preparedCache[id] = (record.fingerprint, completed.snapshot)
                imageFailures[id] = nil
                completedThumbnails.remove(id); menuThumbnails[id] = nil
                diagnostic("已补全并保存 \(completed.imageCount) 张图片，可复制或快捷粘贴。")
                browser.notify(lastDiagnostic)
            }
        } catch {
            // Errors are fixed local messages; signed image URLs never enter logs.
            let message = (error as? ImageCompletionError)?.localizedDescription ?? "图片补全或保存失败，原记录已保留，可重试。"
            imageFailures[id] = message
            if imageFailures.count > 100 { imageFailures.removeValue(forKey: imageFailures.keys.first!) }
            diagnostic(message); browser.notify(message)
        }
    }

    private struct ImageCompletionUnavailableError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct ImageCompletionPendingError: LocalizedError {
        var errorDescription: String? { "这条记录的图片正在补全，请完成后再粘贴。" }
    }

    private func enqueuePaste(_ slot: Int, clickedRecord: HistoryRecord? = nil) {
        guard !quitting, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else {
            diagnostic("请先聚焦目标应用的输入位置。", beep: true); return
        }
        takeover.setInputReady(AXIsProcessTrusted() && CGPreflightPostEventAccess())
        registrations = takeover.registrations
        // Capture an unseen copy immediately instead of waiting up to one poll period.
        guard takeover.shouldCapture else { return }
        let intent = clipboardIntent()
        guard !monitor.hasPendingUnavailableCopy else {
            diagnostic("新复制的内容尚未就绪，已保留系统剪贴板等待补齐；请稍后再按快捷键。", beep: true)
            return
        }
        let selected = clickedRecord ?? (slotRecords.indices.contains(slot - 1) ? slotRecords[slot - 1] : nil)
        pasteActions.enqueue(.paste(selected, slot, pid, DispatchTime.now().uptimeNanoseconds, takeover.revision, intent))
    }

    private func buildApplicationMenu() {
        let main = NSMenu()
        let root = NSMenuItem()
        let applicationMenu = NSMenu()
        let hide = NSMenuItem(title: "隐藏 Mac 复制工具", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let quit = NSMenuItem(title: "退出 Mac 复制工具", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        applicationMenu.addItem(hide)
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(quit)
        root.submenu = applicationMenu; main.addItem(root)
        // WKWebView needs a standard Edit menu for native Command+A/C/X/V and
        // undo/redo routing. The application previously installed no Edit menu.
        let editRoot = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (title, selector, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(NSMenuItem(title: title, action: NSSelectorFromString(selector), keyEquivalent: key))
        }
        editRoot.submenu = editMenu; main.addItem(editRoot)
        let windowRoot = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        let close = NSMenuItem(title: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(close)
        windowRoot.submenu = windowMenu; main.addItem(windowRoot)
        NSApp.mainMenu = main
    }

    private func updateMenu() {
        // The status item opens settings directly. Only Control+Shift+C controls
        // the separate floating history panel.
        for record in records where record.snapshot.contentKind != "file" {
            if !completedThumbnails.contains(record.id), !loadingThumbnails.contains(record.id) {
                loadMenuThumbnail(record.id)
            }
        }
        browser.slots = slotRecords.map { $0?.id }
        browser.fixedBindings = fixedSlots.bindings
        browser.fixedLabels = fixedSlots.bindings.mapValues { id in records.first(where: { $0.id == id })?.snapshot.summary ?? "" }
        browser.launchEnabled = loginLaunch.desiredEnabled
        browser.launchStatus = loginLaunch.statusText
        browser.monitorPaused = monitor.paused
        browser.repeatImagesEnabled = repeatImagesEnabled
        browser.historyLimit = historyLimit
        browser.richImageMode = richImageMode
        browser.captureKey = screenshot.shortcut.value
        browser.captureStatus = screenshot.status
        browser.floatingStatus = floatingHotkey.statusText
        floating.update(slotRecords, scheme:takeover.settings.scheme, fixed:Set(fixedSlots.bindings.keys), thumbnails:menuThumbnails)
        browser.hotkeyScheme = takeover.settings.scheme
        browser.hotkeyEnabled = takeover.settings.enabled
        browser.hotkeyStatus = takeover.status
        browser.hotkeyExclusions = takeover.settings.excludedBundleIDs.sorted()
        browser.lastExternalName = lastExternalName
        browser.lastExternalBundleID = lastExternalBundleID ?? ""
        browser.pendingImageIDs = pendingImageIDs
        browser.imageFailures = imageFailures
        browser.clipboardMode = clipboardMode
        browser.clipboardWait = clipboardWait
        browser.lastDiagnostic = lastDiagnostic
        browser.updateHotkeyControls()
        if browserIDs != browser.slots { browserIDs = browser.slots; browser.refresh() }
    }

    private func loadMenuThumbnail(_ id: UUID) {
        guard let store else { return }
        loadingThumbnails.insert(id)
        Task {
            defer { loadingThumbnails.remove(id) }
            let previews = try? await imagePreviews.images(id: id, store: store, size: 160)
            completedThumbnails.insert(id)
            if let preview = previews?.first, let image = NSImage(data: preview.png) {
                let scale = min(72 / image.size.width, 48 / image.size.height)
                image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
                menuThumbnails[id] = image
                floating.update(slotRecords, scheme:takeover.settings.scheme, fixed:Set(fixedSlots.bindings.keys), thumbnails:menuThumbnails)
                writeReport()
            }
            if completedThumbnails.count > 128 {
                let keep = Set(records.map(\.id))
                completedThumbnails.formIntersection(keep)
                menuThumbnails = menuThumbnails.filter { keep.contains($0.key) }
            }
        }
    }

    private func makeWindow() {
        browser = HistoryBrowser(theme: theme)
        browser.onThemeChange = { [weak self] theme in
            guard let self, theme != self.theme else { return }
            self.theme = theme
            theme.save()
            self.applyTheme()
            self.writeReport()
        }
        browser.imagePreviews = imagePreviews
        browser.onHotkeyCommand = { [weak self] command,value in self?.configureHotkeys(command,value) }
        browser.onCommand = { [weak self] command,id in
            guard let self else { return }
            if command == "copy" || command == "pin" {
                self.pasteActions.enqueue(.manage(command, id, self.clipboardIntent()))
            } else {
                self.actions.enqueue(.manage(command, id, nil))
            }
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760), styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: false)
        window.title = "Mac 复制工具 — 设置"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 660, height: 510)
        window.contentView = browser.view
        applyTheme()
        window.center(); window.makeKeyAndOrderFront(nil)
    }
    private func applyTheme() {
        window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        browser.view.underPageBackgroundColor = theme == .dark ? NSColor(white: 0.095, alpha: 1) : .white
        floating.applyTheme(theme)
    }

    @objc private func toggleFloating() { floating.toggle(); writeReport() }

    @objc private func showWindow() { floating.hide(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); refreshHotKeys() }

    private func diagnostic(_ message: String, beep: Bool = false) {
        lastDiagnostic = message
        if beep { NSSound.beep() }
        updateMenu(); writeReport()
    }

    @objc private func selectDirect() { clipboardMode = false; UserDefaults.standard.set(false, forKey: "clipboardTextMode"); updateMenu() }
    @objc private func selectClipboard() { clipboardMode = true; UserDefaults.standard.set(true, forKey: "clipboardTextMode"); updateMenu() }
    @objc private func selectWait(_ sender: NSMenuItem) { clipboardWait = sender.tag; UserDefaults.standard.set(clipboardWait, forKey: "clipboardWaitMilliseconds"); updateMenu() }
    @objc private func togglePause() { monitor.paused.toggle(); imageRepeat.reset(); UserDefaults.standard.set(monitor.paused, forKey: "monitorPaused"); updateMenu(); writeReport() }
    @objc private func reload() { actions.enqueue(.reload) }
    private func refreshHotKeys() {
        guard !quitting else { takeover.stop(); registrations = []; return }
        let app = NSWorkspace.shared.frontmostApplication
        if let app, app.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalBundleID = app.bundleIdentifier; lastExternalName = app.localizedName ?? app.bundleIdentifier ?? ""
            lastExternalApplication = app
        }
        takeover.setInputReady(AXIsProcessTrusted() && CGPreflightPostEventAccess())
        takeover.activate(app?.bundleIdentifier)
        registrations = takeover.registrations
        imageRepeat.refresh()
        updateMenu(); writeReport()
    }
    private func configureHotkeys(_ command: String, _ value: String = "") {
        takeover.setInputReady(AXIsProcessTrusted() && CGPreflightPostEventAccess())
        takeover.activate(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        var settings = takeover.settings
        switch command {
        case "captureKey":
            screenshot.change(value)
            updateMenu()
            writeReport()
            return
        case "hotkeysToggle": settings.enabled.toggle()
        case "hotkeysCommand": settings.scheme = .command; settings.enabled = true
        case "hotkeysOption": settings.scheme = .option; settings.enabled = true
        case "hotkeysExclusions": settings.excludedBundleIDs = HotKeySettings.parseExclusions(value)
        case "hotkeysExcludeLast": if let id = lastExternalBundleID { settings.excludedBundleIDs.insert(id) }
        case "hotkeysRetry": takeover.retry()
        default: return
        }
        imageRepeat.reset()
        takeover.update(settings)
        settings.save(to: .standard)
        registrations = takeover.registrations
        browserIDs = []
        diagnostic(takeover.status)
    }
    @objc private func toggleHotkeys() { configureHotkeys("hotkeysToggle") }
    @objc private func useCommand() { configureHotkeys("hotkeysCommand") }
    @objc private func useOption() { configureHotkeys("hotkeysOption") }
    @objc private func recheck() { configureHotkeys("hotkeysRetry") }
    @objc private func openPermissions() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        awaitingPermissionReturn = !(AXIsProcessTrusted() && CGPreflightPostEventAccess())
        if !NSWorkspace.shared.open(url) { awaitingPermissionReturn = false }
    }

    private func showPermissionRestartHint() {
        guard awaitingPermissionReturn, window.isVisible, window.attachedSheet == nil else { return }
        awaitingPermissionReturn = false
        let alert = NSAlert()
        if AXIsProcessTrusted() && CGPreflightPostEventAccess() {
            alert.messageText = "授权已开启"
            alert.informativeText = "点击下方按钮，工具会退出并自动重新打开。"
        } else {
            alert.messageText = "开启授权后请退出并重开"
            alert.informativeText = "如果已经在系统设置中开启辅助功能，可点击下方按钮让工具自动重开。"
        }
        alert.addButton(withTitle: "退出并重新打开")
        alert.addButton(withTitle: "稍后")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.restartAfterPermissionChange() }
        }
    }
    private func restartAfterPermissionChange() {
        guard !quitting else { return }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Let the normal AppKit shutdown drain pending history writes before
        // Launch Services can resolve the app path to a fresh process.
        launcher.arguments = ["-c", """
            attempts=0
            while kill -0 "$1" 2>/dev/null; do
                [ "$attempts" -lt 600 ] || exit 1
                attempts=$((attempts + 1))
                /bin/sleep 0.1
            done
            exec /usr/bin/open "$2"
            """, "clipflow-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        do {
            try launcher.run()
            NSApp.terminate(nil)
        } catch {
            diagnostic("无法自动重新打开，请按 ⌘Q 退出后从访达打开。", beep: true)
        }
    }

    @objc private func openStorage() { NSWorkspace.shared.open(directory) }
    @objc private func showStats() {
        guard let store else { return }
        Task {
            do { let stats = try await store.stats(); diagnostic("历史 \(stats.recordCount) 条；本地共 \(ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file))，无自动淘汰。") }
            catch { diagnostic("存储统计失败：\(error.localizedDescription)") }
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func writeReport() {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ClipFlow")
        var report: [String: Any] = ["stage": "v0.10.5-screenshot", "recognitionPrepared": recognitionPrepared, "captureKey": screenshot.shortcut.label, "captureKeyRegistered": screenshot.registered, "theme": theme.rawValue, "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "launchAtLoginDesired": loginLaunch.desiredEnabled, "launchAtLoginState": loginLaunch.state.rawValue,
            "fixedSlots": Dictionary(uniqueKeysWithValues: fixedSlots.bindings.map { (String($0.key), $0.value.uuidString) }),
            "historyLimit": historyLimit, "richImageMode": richImageMode, "floatingHotkeyStatus": floatingHotkey.statusText, "floatingVisible": floating.isVisible, "floatingHoveredSlot": floating.hoveredSlot ?? 0,
            "ready": ready, "paused": monitor?.paused ?? true,
            "accessibilityTrusted": AXIsProcessTrusted(), "postEventAllowed": CGPreflightPostEventAccess(),
            "autoCompleteDingTalkImages": autoCompleteImages, "pendingImageCount": pendingImageIDs.count, "statusClickOpensSettings": statusItem.menu == nil && statusItem.button?.action == #selector(showWindow),
            "floatingThumbnailCount": menuThumbnails.count,
            "savedCopiesThisRun": savedCopies, "cachedRecordIDsNewestFirst": records.map { $0.id.uuidString },
            "hotkeyTakeoverEnabled": takeover.settings.enabled,
            "hotkeyScheme": takeover.settings.scheme.rawValue,
            "hotkeyExcludedBundleIDs": takeover.settings.excludedBundleIDs.sorted(),
            "hotkeyActiveBundleID": takeover.activeBundleID ?? "",
            "hotkeyStatus": takeover.status,
            "hotkeys": registrations.map { ["slot": $0.slot, "label": $0.label, "status": $0.status] as [String: Any] },
            "captureTrace": monitor?.recentCaptures ?? [], "externalClipboardChangesAfterWrite": externalClipboardChanges,
            "repeatImagesEnabled": repeatImagesEnabled, "repeatImageRecoveries": imageRepeat.restorations,
            "wechatScreenshotsArmed": imageRepeat.weChatScreenshotsArmed,
            "pendingCaptureCount": pendingCaptures.count, "pasteQueueCount": pasteActions.count,
            "events": events, "lastDiagnostic": lastDiagnostic,
            "updatedAt": ISO8601DateFormatter().string(from: Date())]
        if #available(macOS 15.4, *) { report["pasteboardAccessBehavior"] = NSPasteboard.general.accessBehavior.rawValue }
        do {
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: logs.appendingPathComponent("diagnostics.json"), options: .atomic)
        } catch { lastDiagnostic = "诊断文件写入失败：\(error.localizedDescription)" }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        showPermissionRestartHint()
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationDidBecomeActive(_ notification: Notification) {
        refreshHotKeys()
        showPermissionRestartHint()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        imageRepeat.reset(); monitor?.stop(); quitting = true; takeover.stop(); floatingHotkey.unregister(); screenshot.stop()
        guard actions.count + pasteActions.count > 0 else { return .terminateNow }
        Task {
            while actions.count + pasteActions.count > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        takeover.stop(); monitor?.stop()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ClipFlowDelegate()
    app.delegate = delegate
    app.run()
    withExtendedLifetime(delegate) {}
}
