import AppKit
import ApplicationServices
import WebKit
import ClipFlowCore
import ImageIO
import PDFKit

@MainActor final class HistoryBrowser: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let view: WKWebView
    var store: HistoryStore?
    var imagePreviews = HistoryImagePreviews()
    private var previewGeneration = 0
    var onCommand: ((String, UUID?) -> Void)?
    var slots: [UUID?] = []
    var fixedBindings: [Int: UUID] = [:]
    var fixedLabels: [Int: String] = [:]
    var launchEnabled = true, launchStatus = ""
    var monitorPaused=false, richImageMode=true
    var repeatImagesEnabled = true
    var captureKey = "0:A", captureStatus = ""
    var historyLimit=0, floatingStatus=""
    var onHotkeyCommand: ((String,String) -> Void)?
    var hotkeyScheme: HotKeyScheme = .command
    var hotkeyEnabled = true
    var hotkeyStatus = ""
    var hotkeyExclusions: [String] = []
    var lastExternalName = "", lastExternalBundleID = ""
    var pendingImageIDs = Set<UUID>()
    var imageFailures: [UUID: String] = [:]
    var clipboardMode = false
    var clipboardWait = 150
    var lastDiagnostic = ""
    func updateHotkeyControls() {
        let payload: [String:Any] = ["scheme":hotkeyScheme.rawValue,"enabled":hotkeyEnabled,
            "status":hotkeyStatus,"exclusions":hotkeyExclusions,"externalName":lastExternalName,
            "externalID":lastExternalBundleID,"clipboardMode":clipboardMode,
            "clipboardWait":clipboardWait,"diagnostic":lastDiagnostic,
            "accessibilityTrusted":AXIsProcessTrusted(),"postEventAllowed":CGPreflightPostEventAccess(),
            "repeatImages":repeatImagesEnabled,"launchEnabled":launchEnabled,"paused":monitorPaused,"historyLimit":historyLimit,"richImageMode":richImageMode,"captureKey":captureKey,"captureStatus":captureStatus,"captureModifiers":CaptureShortcut.modifiers.map { $0.0 },"floatingStatus":floatingStatus,"launchStatus":launchStatus,
            "fixedSlots": fixedBindings.keys.sorted().map { ["slot":$0,"title":String((fixedLabels[$0] ?? "").prefix(80))] as [String:Any] }]
        view.callAsyncJavaScript("window.keySettings(payload)",arguments:["payload":payload],in:nil,in:.page,completionHandler:nil)
    }
    private var query = "", kind = ""
    private var fromDate: Double?, untilDate: Double?
    private var offset = 0, generation = 0, listRequest = 0
    private var revealID: UUID?
    func reveal(_ id: UUID) {
        query = ""; kind = ""; fromDate = nil; untilDate = nil; revealID = id
        refresh()
    }
    var onThemeChange: ((ClipTheme) -> Void)?
    private var theme: ClipTheme
    private static let uiFolder: URL? = {
        if let folder = Bundle.main.url(forResource: "HistoryUI", withExtension: nil) { return folder }
        // SwiftPM keeps resources in a sibling bundle for swift run.
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: "HistoryUI", withExtension: nil)
    }()

    init(theme: ClipTheme) {
        self.theme = theme
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(self, name: "history")
        view.navigationDelegate = self
        do {
            guard let folder = Self.uiFolder else { throw CocoaError(.fileNoSuchFile) }
            view.loadHTMLString(try Self.page(in: folder, theme: theme), baseURL: nil)
        } catch {
            view.loadHTMLString("<meta charset=utf-8><p>历史界面资源不可用，请重新安装完整的 Mac 复制工具。原有历史仍保留在本机。</p>", baseURL: nil)
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateHotkeyControls()
        refresh()
        guard let folder = Self.uiFolder else { return }
        // Keep artwork out of the page source and the paste/monitor queues.
        let ordered = [theme] + ClipTheme.allCases.filter { $0 != theme }
        Task {
            for style in ordered {
                let url = folder.appendingPathComponent(style.rawValue + ".png")
                let encoded = await Task.detached(priority: .utility) {
                    try? Data(contentsOf: url, options: .mappedIfSafe).base64EncodedString()
                }.value
                guard let encoded else { continue }
                webView.callAsyncJavaScript("window.themeArtwork(id,src)",
                    arguments: ["id": style.rawValue, "src": "data:image/png;base64," + encoded], in: nil, in: .page, completionHandler: nil)
            }
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        if action == "theme" {
            guard let value = body["value"] as? String, let choice = ClipTheme(rawValue: value) else { return }
            theme = choice
            onThemeChange?(choice)
            return
        }
        if ["captureKey","hotkeysToggle","hotkeysCommand","hotkeysOption","hotkeysExclusions","hotkeysExcludeLast","hotkeysRetry"].contains(action) {
            onHotkeyCommand?(action,String((body["value"] as? String ?? "").prefix(50_000))); return
        }
        if action == "list" {
            guard let request = body["request"] as? Int, request > listRequest else { return }
            listRequest = request
            let dayRange: DateInterval?
            if let timestamp = body["day"] {
                guard let seconds = timestamp as? Double, seconds.isFinite else {
                    listFailed("无法读取所选日期。", request: request)
                    return
                }
                let date = Date(timeIntervalSince1970: seconds)
                let calendar = Calendar.current
                guard date <= Date(), let day = calendar.dateInterval(of: .day, for: date) else {
                    listFailed("日期不能晚于今天。", request: request)
                    return
                }
                dayRange = day
            } else {
                dayRange = nil
            }
            revealID = nil
            previewGeneration += 1
            query = String((body["query"] as? String ?? "").prefix(300)); kind = body["kind"] as? String ?? ""
            fromDate = dayRange?.start.timeIntervalSince1970
            untilDate = dayRange?.end.timeIntervalSince1970
            offset = max(0, body["offset"] as? Int ?? 0) / 20 * 20
            refresh(); return
        }
        if action == "fixCurrent" || action.hasPrefix("historyLimit:") || action.hasPrefix("fixSlot:") || action.hasPrefix("unfixSlot:") {
            let id = (body["id"] as? String).flatMap(UUID.init(uuidString:))
            onCommand?(action,id); return
        }
        if ["repeatImageToggle","floatToggle","richEditable","richImage","launchToggle","launchManage","launchRetry","launchSettings","permissions","pause","direct","clipboard","wait150","wait300","wait500","storage","stats","reload","quit"].contains(action) {
            onCommand?(action,nil); return
        }
        guard let raw = body["id"] as? String, let id = UUID(uuidString: raw) else { return }
        if action == "preview" { preview(id); return }
        if ["pin","copy","delete"].contains(action) { onCommand?(action,id) }
    }
    func refresh() {
        guard let store else { return }
        generation += 1
        let current = generation, request = listRequest, q = query, filter = kind, requested = revealID, oldPage = offset
        let from = fromDate, until = untilDate
        Task {
            do {
                let page: Int
                if let requested {
                    guard let found = try await store.pageOffset(containing:requested, pageSize: 20) else {
                        guard current == generation else { return }
                        revealID = nil; notify("该历史记录已不存在，请刷新后重选。"); return
                    }
                    page = found
                } else { page = oldPage }
                let result = try await store.summaryPage(query: q, kind: filter, offset: page, from: from, until: until)
                let rows = result.rows
                guard current == generation else { return }
                let data = try JSONEncoder().encode(rows)
                var object = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
                for index in object.indices {
                    if let id = UUID(uuidString: object[index]["id"] as? String ?? "") {
                        let assigned = slots.indices.filter { slots[$0] == id }
                        if !assigned.isEmpty { object[index]["shortcut"] = assigned.map { hotkeyScheme.symbol + HotKeyService.labels[$0] + (fixedBindings[$0 + 1] != nil ? " 📌固定" : "") }.joined(separator: " / ") + (hotkeyEnabled ? "" : "（已释放）") }
                        object[index]["currentSlot"] = assigned.first.map { $0 + 1 } ?? 0
                        object[index]["fixedSlot"] = fixedBindings.keys.sorted().first(where: { fixedBindings[$0] == id }) ?? 0
                        object[index]["imagePending"] = pendingImageIDs.contains(id)
                        object[index]["imageFailure"] = imageFailures[id] ?? ""
                        object[index]["files"] = filePayload(rows[index].files)
                    }
                }
                let stats = try await store.stats()
                guard current == generation else { return }
                offset = result.offset
                send(["rows":object,"total":stats.recordCount,"matches":result.total,"offset":result.offset,"bytes":stats.totalBytes,"focusID":requested?.uuidString ?? "", "request":request])
                if let requested { revealID = nil; preview(requested) }
                for row in rows {
                    guard current == generation else { return }
                    if row.kind == "image" || row.kind == "rich" {
                        let images = try? await imagePreviews.images(id: row.id, store: store, size: 280)
                        guard current == generation else { return }
                        view.callAsyncJavaScript("window.setThumbnail(id,url)", arguments: ["id":row.id.uuidString,"url":images?.first?.dataURL ?? ""], in:nil, in:.page, completionHandler:nil)
                    }
                }
                if let requested, current == generation {
                    view.callAsyncJavaScript("window.focusHistory(id,true)",arguments:["id":requested.uuidString],in:nil,in:.page,completionHandler:nil)
                }
            } catch {
                if current == generation { listFailed(error.localizedDescription, request: request) }
            }
        }
    }
    private func listFailed(_ message: String, request: Int) {
        view.callAsyncJavaScript("window.listFailed(message,request)", arguments: ["message":message,"request":request],
                                 in: nil, in: .page, completionHandler: nil)
    }
    func notify(_ message: String) {
        view.callAsyncJavaScript("window.statusMessage(message)", arguments: ["message":message], in: nil, in: .page, completionHandler: nil)
    }
    private func send(_ payload: [String: Any]) {
        view.callAsyncJavaScript("window.render(payload)", arguments: ["payload":payload], in: nil, in: .page, completionHandler: nil)
    }
    private func filePayload(_ files: [HistoryFilePresentation]) -> [[String:String]] {
        files.map { ["name":$0.name,"typeLabel":$0.typeLabel,"icon":HistoryFileIcons.dataURL(for:$0)] }
    }
    private func preview(_ id: UUID) {
        guard let store else { return }
        previewGeneration += 1
        let token = previewGeneration, request = listRequest
        view.callAsyncJavaScript("window.beginPreview(id,request)",arguments:["id":id.uuidString,"request":request],in:nil,in:.page,completionHandler:nil)
        Task {
            do {
                let images = try await imagePreviews.images(id: id, store: store, size: 1100, limit: 12)
                guard token == previewGeneration else { return }
                guard let row = try await store.load(limit: 1, id: id).first else {
                    if token == previewGeneration { previewFailed("该记录已不存在。", id: id, request: request) }
                    return
                }
                let prepared = try await store.preparedSnapshot(id: id)
                guard token == previewGeneration else { return }
                let snap = prepared ?? row.snapshot
                var urls = images.map(\.dataURL)
                if snap.contentKind != "file", urls.isEmpty, let data = snap.items.first?.representations["com.adobe.pdf"], let page = PDFDocument(data:data)?.page(at:0),
                   let tiff = page.thumbnail(of:NSSize(width:700,height:900),for:.mediaBox).tiffRepresentation,
                   let bitmap = NSBitmapImageRep(data:tiff), let png = bitmap.representation(using:.png,properties:[:]) {
                    urls = ["data:image/png;base64," + png.base64EncodedString()]
                }
                guard token == previewGeneration else { return }
                let text = String((snap.plainText ?? snap.summary).prefix(50_000))
                let files = snap.contentKind == "file" ? filePayload(snap.fileURLs.map(HistoryFilePresentation.init)) : []
                view.callAsyncJavaScript("window.preview(text,urls,files,id,request)",arguments:["text":text,"urls":urls,"files":files,"id":id.uuidString,"request":request],in:nil,in:.page,completionHandler:nil)
            } catch {
                if token == previewGeneration { previewFailed(error.localizedDescription, id: id, request: request) }
            }
        }
    }
    private func previewFailed(_ message: String, id: UUID, request: Int) {
        view.callAsyncJavaScript("window.previewFailed(message,id,request)",arguments:["message":message,"id":id.uuidString,"request":request],
                                 in:nil,in:.page,completionHandler:nil)
    }
    static func page(in folder: URL, theme: ClipTheme) throws -> String {
        func read(_ name: String) throws -> String {
            try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        }
        // Only local application constants are compiled into the trusted page.
        // Clipboard content always travels separately as JavaScript arguments.
        let choices = ClipTheme.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        let menu = String(decoding: try JSONEncoder().encode(choices), as: UTF8.self)
        let script = try read("app.js").replacingOccurrences(of: "/*__THEMES__*/", with: menu)
        return try read("index.html")
            .replacingOccurrences(of: "__THEME__", with: theme.rawValue)
            .replacingOccurrences(of: "/*__STYLE__*/", with: read("style.css"))
            .replacingOccurrences(of: "/*__SCRIPT__*/", with: script)
    }
}
