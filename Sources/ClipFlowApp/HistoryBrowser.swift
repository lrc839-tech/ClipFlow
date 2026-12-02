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
            "repeatImages":repeatImagesEnabled,"launchEnabled":launchEnabled,"paused":monitorPaused,"historyLimit":historyLimit,"richImageMode":richImageMode,"floatingStatus":floatingStatus,"launchStatus":launchStatus,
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
    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(self, name: "history")
        view.navigationDelegate = self
        view.loadHTMLString(Self.html, baseURL: nil)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { updateHotkeyControls(); refresh() }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        if ["hotkeysToggle","hotkeysCommand","hotkeysOption","hotkeysExclusions","hotkeysExcludeLast","hotkeysRetry"].contains(action) {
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
        view.callAsyncJavaScript("document.getElementById('status').textContent=message", arguments: ["message":message], in: nil, in: .page, completionHandler: nil)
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
    static let html = #"""
<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>mac复制工具 设置与历史</title><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; base-uri 'none'; form-action 'none'">
<style>
:root{font:14px -apple-system,BlinkMacSystemFont,sans-serif;color:#243047;background:#f3f6fb}*{box-sizing:border-box}body{margin:0}header{background:#fff;padding:25px 30px;border-bottom:1px solid #e2e7ef;display:flex;justify-content:space-between;align-items:center}h1{margin:0;font-size:26px;letter-spacing:-1px}small{color:#708095}button,input,select{font:inherit}button{cursor:pointer;border:1px solid #d4deeb;background:white;border-radius:7px;padding:7px 11px;color:#324568}button:hover{background:#eaf1fe}button.selected{background:#dce7ff;border-color:#6486dd;color:#153fa6}input{flex:1;min-width:100px;padding:11px;border:1px solid #d4deeb;border-radius:9px}select{padding:9px;border:1px solid #d4deeb;border-radius:9px;background:white}.bar{display:flex;gap:10px;padding:20px 30px}.layout{display:grid;grid-template-columns:minmax(350px,1fr) minmax(220px,.65fr);gap:20px;padding:0 30px 25px}.row{background:white;border:1px solid #e1e7f0;border-radius:11px;margin-bottom:10px;padding:15px}.row.pinned{border-left:4px solid #436ff1}.meta{display:flex;gap:8px;align-items:center;color:#7b879d;font-size:12px}.badge{background:#eef2ff;color:#4164c6;padding:3px 7px;border-radius:5px}.content{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.6;margin:10px 0;max-height:90px;overflow:hidden}.actions{display:flex;gap:6px}aside{background:white;padding:20px;border-radius:12px;align-self:start;position:sticky;top:15px}pre{white-space:pre-wrap;overflow-wrap:anywhere;max-height:400px;overflow:auto;font:13px/1.6 -apple-system,sans-serif}img{max-width:100%;max-height:500px}.thumb{display:block;max-width:180px;max-height:116px;object-fit:contain;margin:12px 0;border-radius:7px;border:1px solid #dce3ef;cursor:zoom-in;background:#f4f6fa}.thumb[hidden]{display:none}.preview-image{display:block;margin:12px 0;cursor:zoom-in}dialog{border:0;border-radius:14px;max-width:94vw;max-height:94vh;padding:18px}dialog::backdrop{background:#142037bb}dialog img{display:block;max-width:88vw;max-height:82vh}.file-list{display:grid;gap:8px;margin:10px 0}.file-entry{display:flex;gap:10px;align-items:center;overflow-wrap:anywhere}.file-icon{width:28px;height:28px;object-fit:contain;flex:none}.file-name{font-size:13px;line-height:1.5}.image-state{color:#7b879d;font-size:12px}footer{display:flex;justify-content:space-between;align-items:center;padding:10px 0}#status{padding:8px 30px;color:#5f708b;overflow-wrap:anywhere}.note{font-size:12px;color:#7b879d;line-height:1.7}@media(max-width:720px){.layout{grid-template-columns:1fr}.bar{flex-wrap:wrap}}
aside{position:static!important;align-self:start;max-height:none!important;height:auto;overflow:visible!important}#pictures img{max-height:none!important;height:auto;max-width:100%}#preview{max-height:none!important;overflow:visible;white-space:pre-wrap;overflow-wrap:anywhere}.switch{display:inline-flex;align-items:center;gap:8px}.switch input{appearance:none;flex:none;min-width:0;width:36px;height:22px;padding:2px;border:0;border-radius:12px;background:#b8c2d4;cursor:pointer}.switch input:before{content:'';display:block;width:18px;height:18px;border-radius:50%;background:white;transition:transform .15s}.switch input:checked{background:#4168d8}.switch input:checked:before{transform:translateX(14px)}.row .actions{flex-wrap:wrap}
.segmented{display:inline-flex;padding:3px;border-radius:9px;background:#dce4f3;border:1px solid #cad5e8;gap:3px}.segmented button{min-width:104px;border:0;background:transparent;padding:8px 18px;color:#52627c}.segmented button.selected{background:white;color:#2049aa;box-shadow:0 1px 4px #20365620}.row.fixed{border:2px solid #67aa7d;background:linear-gradient(135deg,#f4fcf5 0%,#e6f5e9 100%);box-shadow:0 2px 7px #287b3f0a}.row.fixed .meta{color:#4d7e5b}

:root{font-size:13px;background:#f2f5fa;color:#243247}body{padding-bottom:22px}header{padding:22px 28px;background:linear-gradient(120deg,#fff,#f8fbff);border-bottom:1px solid #e0e7f0}h1{font-size:25px;letter-spacing:-.7px}h1 small{font-size:18px;font-weight:500;margin-left:7px;color:#8190a5}.note{font-size:12px;line-height:1.75;color:#7c8b9e}button{padding:7px 12px;border-radius:8px;font-size:12px;font-weight:500;transition:background .15s,border-color .15s,box-shadow .15s}button:hover{border-color:#8da7d1;box-shadow:0 2px 5px #30528c0b}button:focus-visible,input:focus-visible,select:focus-visible{outline:2px solid #739ee8;outline-offset:2px}button:disabled{opacity:.45;cursor:default}.segmented{background:#e5ebf5;border:1px solid #d6dfed;border-radius:11px;padding:4px;gap:4px}.segmented button{font-size:13px;padding:8px 20px;border-radius:7px;min-width:110px}.segmented button.selected{box-shadow:0 1px 5px #223c6520;color:#244f9c}details>summary{cursor:pointer;font-weight:600}textarea{border:1px solid #d3ddea;border-radius:9px;padding:10px}.bar{padding:19px 28px;gap:10px}.bar input,.bar select{background:#fff;border-radius:10px;font-size:13px}.layout{gap:22px;padding:0 28px 26px;grid-template-columns:minmax(360px,1fr) minmax(250px,.68fr)}.row{border:1px solid #dce4ef;box-shadow:0 2px 6px #203b6605;padding:18px;border-radius:14px;margin-bottom:13px;scroll-margin-top:20px}.row .meta{font-size:11px;line-height:1.6;gap:9px;flex-wrap:wrap}.row .content{font-size:13px;line-height:1.7;margin:13px 0 16px;max-height:96px}.row .actions{gap:7px}.row .actions button:nth-child(3){color:#2456ab;background:#f1f6ff;border-color:#cddcf5}.row .actions button:last-child{color:#826c71}.row.fixed{border:2px solid #6dad82;background:linear-gradient(130deg,#f6fcf7,#e6f5e9)}.row.current{outline:2px solid #84a6da;outline-offset:3px}.row.fixed.current{outline-color:#77a987}.thumb{border-radius:9px;max-width:160px;max-height:108px;margin:13px 0}.layout aside{border:1px solid #e2e9f1;box-shadow:0 3px 12px #26456b05;padding:20px 22px;border-radius:14px}aside h3{font-size:16px;margin-top:0;color:#2c3d55}aside pre{font-size:13px;line-height:1.8}#status:not(:empty){margin:0 28px 15px;padding:10px 14px;border-radius:9px;background:#eaf1fb;color:#45648d}#status:empty{padding:0}@media(max-width:720px){.layout{grid-template-columns:1fr}.layout aside{margin-top:0!important}header{gap:14px;flex-wrap:wrap}.bar{flex-wrap:wrap}}
.header-status{display:flex;flex-direction:column;align-items:flex-end;gap:5px;flex:none}.permission-state{display:inline-flex;align-items:center;gap:6px;padding:5px 11px;border-radius:999px;font-size:12px;line-height:1.35;font-weight:600;background:#edf1f7;color:#718198;white-space:nowrap}.permission-state:before{content:'';width:6px;height:6px;border-radius:50%;background:currentColor}.permission-state[data-state="authorized"]{color:#28734b;background:#e4f3e9}.permission-state[data-state="unauthorized"]{color:#9b6417;background:#fff0d9}button.permission-state{border:1px solid transparent;padding:6px 13px;transition:background .15s,border-color .15s,box-shadow .15s,transform .12s}button.permission-state:disabled{opacity:1;cursor:default;box-shadow:none}button.permission-state[data-state="authorized"]{border-color:#c6e5d1}button.permission-state[data-state="unauthorized"]{color:#fff;background:#d97706;border-color:#c06604;box-shadow:0 2px 8px #d9770633;cursor:pointer}button.permission-state[data-state="unauthorized"]:hover{background:#bd6504;border-color:#a35603;box-shadow:0 3px 10px #d9770640}button.permission-state[data-state="unauthorized"]:active{transform:translateY(1px)}.product-guide{padding:14px 28px 18px;background:linear-gradient(180deg,#f8fbff,#f2f5fa)}.guide-head{display:flex;align-items:baseline;gap:10px;margin:0 0 11px}.guide-title{font-size:15px;font-weight:700;color:#1e3354;margin:0}.guide-subtitle{font-size:12px;color:#7b8da5}.guide-primary{padding:18px 20px;border:1px solid #c9dcf8;border-radius:14px;background:linear-gradient(135deg,#ffffff 0%,#f2f7ff 100%);box-shadow:0 4px 14px #2151a00d}.guide-primary-head{display:flex;align-items:center;gap:9px;flex-wrap:wrap;margin:0 0 13px}.guide-badge{font-size:11px;font-weight:700;color:#1f56b3;background:#e4eeff;border:1px solid #c9dcff;padding:2px 8px;border-radius:999px}.guide-primary h3{font-size:16px;font-weight:700;color:#193159;margin:0}.guide-flow{display:grid;grid-template-columns:minmax(0,1fr) auto minmax(0,1.2fr);gap:14px;align-items:stretch}.guide-step{display:flex;gap:11px;align-items:flex-start;padding:12px 14px;border-radius:11px;background:#ffffffd9;border:1px solid #dbe6f7}.guide-step-num{flex:none;width:22px;height:22px;border-radius:999px;background:#2962c7;color:#fff;font-size:12px;font-weight:700;display:inline-flex;align-items:center;justify-content:center;margin-top:1px}.guide-step-body strong{display:block;font-size:13px;color:#1f385f;margin-bottom:4px}.guide-step-body p{font-size:12px;color:#516682;line-height:1.7;margin:0}.guide-arrow{align-self:center;font-size:16px;font-weight:700;color:#7da0d6}.guide-keys{display:inline-flex;gap:5px;align-items:center;flex-wrap:wrap;margin:4px 0 6px;padding:4px 9px;border-radius:8px;background:#eaf2ff;border:1px solid #cde0ff;font-size:12px;color:#1d4a96;font-weight:600}.guide-keys code{font:12px ui-monospace,monospace;font-weight:700;letter-spacing:.3px}.guide-secondary{display:flex;flex-wrap:wrap;gap:8px 18px;margin-top:11px;padding:10px 14px;border-radius:10px;background:#ffffff8c;border:1px solid #e4ebf4;font-size:11.5px;color:#73849b;line-height:1.65}.guide-secondary-item strong{color:#596d88;font-weight:600;margin-right:4px}kbd{font:inherit;font-size:.94em;white-space:nowrap;color:#39557a;background:#eef3fa;border:1px solid #d7e2f0;border-radius:4px;padding:1px 5px}.advanced-group{margin:15px 0 20px;padding-bottom:8px;border-bottom:1px solid #e3eaf2}.advanced-group h3{font-size:13px;color:#4c6688;margin:12px 0 2px}.setting-row{display:flex;align-items:center;justify-content:space-between;gap:22px;padding:14px 0;border-bottom:1px solid #edf1f6}.setting-row strong{font-size:13px;font-weight:600}.setting-row .note{margin:5px 0 0}.setting-row .switch,.setting-row>.segmented,.setting-row>button,.setting-controls{flex:none}.setting-controls{display:inline-flex;align-items:center;gap:10px;flex-wrap:wrap}.app-exclusions{padding:12px 0}.setting-row:last-child{border-bottom:0}@media(max-width:850px){.guide-flow{grid-template-columns:1fr}.guide-arrow{display:none}.setting-row{align-items:flex-start;flex-wrap:wrap;gap:10px}.header-status .note{font-size:11px}}
.date-bar{display:flex;align-items:center;flex-wrap:wrap;gap:8px 16px;padding:0 28px 16px}.date-bar input{width:auto;min-width:0;padding:6px 8px;background:white;color:inherit}.date-bar label{display:inline-flex;align-items:center;gap:7px}footer{justify-content:flex-start;flex-wrap:wrap;gap:8px}footer form{display:inline-flex;align-items:center;gap:6px}#jumpPage{width:68px;min-width:0;padding:6px 7px}.row .content{display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:3;max-height:none}
.date-field{display:inline-grid;position:relative;min-width:108px}.date-field input{width:100%}.date-placeholder{position:absolute;inset:0;display:none;align-items:center;padding:6px 8px;border:1px solid #d4deeb;border-radius:10px;background:white;color:#5f708b;pointer-events:none}
.date-field.empty:not(:focus-within) input{opacity:0}.date-field.empty:not(:focus-within) .date-placeholder{display:flex}
#historyFilters{scroll-margin-top:10px}
</style>
<header><div><h1>mac复制工具 <small>剪贴板历史</small></h1><div id="auth" class="note">正在检查输入权限…</div></div><div class="header-status"><button type="button" id="permissionState" class="permission-state" data-state="checking" aria-live="polite" onclick="if(this.dataset.state==='unauthorized')send('permissions')" disabled>检测中</button><span id="permissionHint" class="note">输入授权状态</span></div></header>
<section class="product-guide" aria-label="快速入门">
<div class="guide-head"><h2 class="guide-title">快速入门</h2><span class="guide-subtitle">自动收录文字、Markdown、图片、文件与图文历史</span></div>
<div class="guide-primary">
<div class="guide-primary-head"><span class="guide-badge">核心用法</span><h3>连续复制多个内容，再按快捷键依次粘贴</h3></div>
<div class="guide-flow">
<div class="guide-step"><span class="guide-step-num">1</span><div class="guide-step-body"><strong>放心连续复制多个</strong><p>正常用 <kbd>Command+C</kbd> 复制或 <kbd>Command+X</kbd> 剪切多条内容，新复制不会覆盖旧内容，最新记录自动排在第 1 位。</p></div></div>
<div class="guide-arrow" aria-hidden="true">→</div>
<div class="guide-step"><span class="guide-step-num">2</span><div class="guide-step-body"><strong>按快捷键依次粘贴</strong><div class="guide-keys"><kbd id="guideModifier">Command</kbd><span>＋</span><code>1 2 3 4 5 6 7 8 9 0 - =</code></div><p>先点目标输入框，直接按对应组合粘贴第 1～12 条内容（例如连按 1、2、3 依次粘贴）。</p></div></div>
</div>
</div>
<div class="guide-secondary" aria-label="其他辅助功能">
<span class="guide-secondary-item"><strong>浮窗速览</strong><kbd>Control+Shift+C</kbd> 开关 12 槽浮窗，点击粘贴，浮窗保持打开</span>
<span class="guide-secondary-item"><strong>固定与置顶</strong>前 12 条可固定不滚动；相同内容自动合并置前；点“移到第1条”同时更新 Command+V</span>
<span class="guide-secondary-item"><strong>延续粘贴</strong>快捷粘贴或点“复制”后，可继续用 <kbd>Command+V</kbd> 粘贴；<span id="guideSchemeHint">默认 Command，可在高级设置切换 Option</span></span>
</div>
</section>
<details style="margin:16px 30px;padding:16px;background:white;border:1px solid #d4deeb;border-radius:9px">
<summary>高级设置</summary>
<section class="advanced-group"><h3>常用设置</h3>
<div class="setting-row"><div><strong>监听复制与剪切</strong><p class="note">开启后自动收录新内容；暂停期间的内容不会补录。</p></div><label class="switch"><input id="monitorSwitch" role="switch" type="checkbox" checked onchange="send('pause')">监听复制</label></div>
<div class="setting-row"><div><strong>跨应用输入授权</strong> <span id="permissionSettingsState" class="permission-state" data-state="checking" role="status">检测中</span><p id="permissionDetails" class="note">正在检查系统授权状态。</p></div><button id="permissionSettings" onclick="send('permissions')">权限设置</button></div>
<div class="setting-row"><div><strong>快捷键模式</strong><p id="keyStatus" class="note">正在检查快捷键…</p></div><div class="segmented" role="group" aria-label="快捷键模式"><button id="commandMode" aria-pressed="true" onclick="send('hotkeysCommand')">Command</button><button id="optionMode" aria-pressed="false" onclick="send('hotkeysOption')">Option</button></div></div>
<details class="app-exclusions"><summary>按应用排除</summary><p class="note">被排除应用置于前台后，释放全部12键，恢复其原快捷键。应用切换存在通知处理间隔；排除不暂停剪贴板收录。</p><textarea id="exclusions" rows="2" style="width:100%;font:inherit" placeholder="应用 Bundle ID，每行一个，例如 com.microsoft.edgemac"></textarea><button onclick="window.webkit.messageHandlers.history.postMessage({action:'hotkeysExclusions',value:$('exclusions').value})">保存排除列表</button> <button id="excludeLast" onclick="send('hotkeysExcludeLast')">排除上次前台应用</button></details>
<p class="note">接管开启会占用浏览器切标签、缩放等同组合功能；无法保证抢占系统或其他已注册全局快捷键。空槽仍占用组合，暂停监听不会释放快捷键。</p>
<div class="setting-row"><div><strong>登录 Mac 时自动启动</strong><p id="launchStatus" class="note"></p><p class="note">默认开启，可随时取消；如未生效可点“系统登录项”重试注册并打开系统设置。</p></div><div class="setting-controls"><button onclick="send('launchManage')">系统登录项</button><label class="switch"><input role="switch" id="launchAtLogin" type="checkbox" checked onchange="send('launchToggle')">开机自启</label></div></div>
</section>

<strong>固定快捷键</strong><p class="note">在前12条历史上点击“固定当前快捷键”。固定槽不随新复制滚动；其余槽按新旧顺序填充，固定内容不会重复占用滚动槽。绑定已有槽位会替换该槽原绑定。</p><div id="fixedSlots"></div>
<p>最多保存历史条数</p><select id="historyLimit" aria-label="最多保存历史条数" onchange="setLimit(this.value)"><option value="100">100</option><option value="500">500</option><option value="1000">1000</option><option value="5000">5000</option><option value="0" selected>♾️ 不限</option></select>
<div id="limitConfirmation" hidden style="margin-top:12px;padding:12px;background:#fff4de;border-radius:8px"><p>将上限改为 <strong id="pendingLimit"></strong> 条，并移除最旧的未固定历史；清理前先备份索引。</p><button onclick="confirmLimit()">应用上限并清理</button> <button onclick="cancelLimit()">取消</button></div>
<p class="note">上限包含固定记录，固定记录不清理。降低上限会移除最旧的未固定记录，首次清理前备份索引；旧数据文件保留，不等于磁盘空间上限。</p>
<div class="setting-row"><div><strong>空剪贴板重贴图片</strong><p class="note">微信截图或从历史选图后，若剪贴板很快被清空，1 分钟内在本机按 ⌘V 可补回图片。需要辅助功能权限。新复制的内容优先。</p></div><label class="switch"><input id="repeatImages" role="switch" type="checkbox" onchange="send('repeatImageToggle')">允许重贴</label></div>
<p>钉钉图文粘贴格式</p><div class="segmented" role="group" aria-label="图文粘贴格式"><button id="richEditable" onclick="send('richEditable')">可编辑图文</button><button id="richImage" onclick="send('richImage')">整图兼容</button></div>
<p class="note">默认“整图兼容”：把已补全的整条钉钉图文合成一张图片，微信、Codex、备忘录等应用都能直接粘贴出完整图文（文字不可单独编辑）。切到“可编辑图文”可保留可编辑文字和独立图片，但需目标软件支持（如备忘录）；原始历史始终保留。</p>
<p><button onclick="send('floatToggle')">显示／隐藏悬浮窗</button> <span id="floatingStatus" class="note"></span></p>
<p>钉钉文档图片</p>
<p class="note">自动补全已开启，无需手动操作。</p>
<p class="note">复制或剪切含钉钉图片链接的富文本时，后台访问 HTTPS 钉钉图片地址，将图片保存到本地历史。不会读取浏览器登录信息。完成后提供带实际图片的富文本；只有一张图片且无文字时提供图片。其他来源可保留原记录；链接过期请回钉钉重新复制。图片最多12张、单张8MiB；完整排版和目标软件兼容性需实测。</p>
<p>快捷键的纯文本粘贴方式</p>
<button id="directMode" onclick="send('direct')">短纯文本快速输入</button>
<button id="clipboardMode" onclick="send('clipboard')">系统剪贴板粘贴</button>
<p class="note">短纯文本快速输入：2048字以内的纯文本直接模拟键盘写入，连按 ⌘1/⌘2/⌘3 速度最快（同时同步剪贴板供 ⌘V 使用）；若个别软件收不到文字，请改选“系统剪贴板粘贴”（统一写入剪贴板再模拟 ⌘V，兼容性最好）。</p>
<p>剪贴板消费等待</p>
<button id="wait150" onclick="send('wait150')">150ms</button>
<button id="wait300" onclick="send('wait300')">300ms</button>
<button id="wait500" onclick="send('wait500')">500ms</button>
<p class="note">仅在走“系统剪贴板粘贴”（图片、文件、富文本或上方选剪贴板粘贴）时生效：发完 ⌘V 后短暂等待再处理下一条。不能设为 0ms，否则连按多条快捷键时目标软件还没读完上一条就被下一条覆盖导致串内容；默认 150ms，慢应用若串内容可调大。</p>
<p id="storageSummary" class="note">正在读取本地存储占用…</p>
<p><button onclick="send('storage')">打开本地历史目录</button>
<button onclick="send('reload')">重新加载并校验历史</button></p>
<p id="diagnostic" class="note"></p>
<button onclick="send('quit')">退出 mac复制工具</button>
</details>
<div id="historyFilters">
<div class="bar"><input id="query" placeholder="搜索摘要、文件名或格式标识（文本前4096字节）"><select id="kind"><option value="">全部格式</option><option value="text">纯文本</option><option value="markdown">Markdown</option><option value="rich">富文本 / HTML</option><option value="image">图片</option><option value="file">文件</option><option value="pdf">PDF</option><option value="custom">自定义</option></select><button onclick="resetPage()">刷新</button></div>
<div class="date-bar"><label>日期 <span class="date-field"><input id="historyDay" type="date"><span class="date-placeholder" aria-hidden="true">选择日期</span></span></label><button id="previousDay" type="button">前一天</button><button id="nextDay" type="button">后一天</button><button id="clearDates" type="button" aria-pressed="true">全部日期</button></div>
</div>
<div id="status">正在读取本地历史…</div><div class="layout"><main><div id="list"></div><footer><button id="prev">上一页</button><span id="count"></span><button id="next">下一页</button><form id="jumpForm"><label for="jumpPage">页码</label><input id="jumpPage" type="number" min="1" step="1" required><button id="jumpButton">跳转</button></form></footer></main><aside><h3>内容预览</h3><div id="previewFiles" class="file-list"></div><div id="pictures"></div><pre id="preview">选择一条记录查看内容。图片与 PDF 可查看缩略图。</pre><p class="note">复制后可到目标应用按 Command+V。图片以图像格式提供，其他文件保存引用。删除仅移除历史索引，数据文件暂保留。</p></aside></div><dialog id="zoom"><button onclick="$('zoom').close()">关闭大图</button><img id="zoomImage" alt="历史图片大图"></dialog>
<script>
let selectedHistoryID=null;
const emptyPreview='选择一条记录查看内容。图片与 PDF 可查看缩略图。';
function clearPreview(){
  selectedHistoryID=null;
  $('pictures').replaceChildren();
  $('previewFiles').replaceChildren();
  $('preview').textContent=emptyPreview;
  if($('zoom').open)$('zoom').close();
  $('zoomImage').removeAttribute('src');
}
function alignPreview(){
  const list=$('list');
  const selected=list.querySelector('.row.current');
  const aside=document.querySelector('.layout aside');
  const offset=selected ? Math.max(0,selected.getBoundingClientRect().top-list.getBoundingClientRect().top) : 0;
  const margin=offset+'px';
  if(aside.style.marginTop!==margin)aside.style.marginTop=margin;
}
const historyLayoutObserver=new ResizeObserver(alignPreview);
window.focusHistory=(id,scroll=true)=>{
  selectedHistoryID=id;
  let chosen=null;
  for(const card of $('list').children){
    const active=card.dataset.id===id;
    card.classList.toggle('current',active);
    if(active)chosen=card;
  }
  alignPreview();
  if(scroll && chosen)chosen.scrollIntoView({behavior:'smooth',block:'start'});
};
window.beginPreview=(id,request)=>{
  if(request!==listRequest || !Array.from($('list').children).some(card=>card.dataset.id===id))return;
  clearPreview();
  window.focusHistory(id,true);
  $('preview').textContent='正在加载预览…';
};
window.previewFailed=(message,id,request)=>{
  if(request===listRequest && id===selectedHistoryID)$('preview').textContent=message;
};
let pendingHistoryLimit=null;
function setLimit(value){if(value==='0'){pendingHistoryLimit=null;$('limitConfirmation').hidden=true;send('historyLimit:0');return;}pendingHistoryLimit=value;$('pendingLimit').textContent=value;$('limitConfirmation').hidden=false}
function confirmLimit(){if(pendingHistoryLimit===null)return;const value=pendingHistoryLimit;pendingHistoryLimit=null;$('limitConfirmation').hidden=true;send('historyLimit:'+value)}
function cancelLimit(){pendingHistoryLimit=null;$('limitConfirmation').hidden=true;$('historyLimit').value=$('historyLimit').dataset.accepted||'0'}
let page=0, pages=0, timer, listRequest=0;
const pageSize=20, $=id=>document.getElementById(id);
function send(action,id){window.webkit.messageHandlers.history.postMessage({action,id})}
function localDateValue(date){
  const pad=n=>String(n).padStart(2,'0');
  return String(date.getFullYear()).padStart(4,'0')+'-'+pad(date.getMonth()+1)+'-'+pad(date.getDate());
}
function updateDayControls(){
  const input=$('historyDay');
  input.max=localDateValue(new Date());
  const allDates=!input.value;
  input.parentElement.classList.toggle('empty',allDates);
  $('nextDay').disabled=allDates || input.value>=input.max;
  $('clearDates').setAttribute('aria-pressed',String(allDates));
  $('clearDates').classList.toggle('selected',allDates);
}
function setPagination(current,total){
  page=current;
  pages=total;
  $('prev').disabled=page===0;
  $('next').disabled=page+1>=pages;
  $('jumpPage').max=pages;
  $('jumpPage').value=pages?String(page+1):'';
  $('jumpPage').disabled=$('jumpButton').disabled=pages===0;
}
function load(targetPage){
  clearTimeout(timer);
  updateDayControls();
  const input=$('historyDay');
  if(input.value && !input.reportValidity())return;
  const filters=$('historyFilters');
  if(filters.getBoundingClientRect().top<0)filters.scrollIntoView({block:'start'});
  historyLayoutObserver.disconnect();
  $('list').replaceChildren();
  clearPreview();
  alignPreview();
  setPagination(0,0);
  $('count').textContent='';
  $('status').textContent='正在读取历史…';
  const message={action:'list',request:++listRequest,query:$('query').value,kind:$('kind').value,offset:targetPage*pageSize};
  if(input.value)message.day=new Date(input.value+'T00:00:00').getTime()/1000;
  window.webkit.messageHandlers.history.postMessage(message);
}
function resetPage(){load(0)}
function shiftDay(delta){
  const input=$('historyDay');
  const selected=input.value?new Date(input.value+'T00:00:00'):new Date();
  selected.setDate(selected.getDate()+delta);
  const day=localDateValue(selected);
  if(day>localDateValue(new Date()))return;
  input.value=day;
  resetPage();
}
$('query').oninput=()=>{clearTimeout(timer);timer=setTimeout(resetPage,250)};
for(const id of ['kind','historyDay'])$(id).onchange=resetPage;
$('previousDay').onclick=()=>shiftDay(-1);
$('nextDay').onclick=()=>shiftDay(1);
$('clearDates').onclick=()=>{$('historyDay').blur();$('historyDay').value='';resetPage()};
window.addEventListener('focus',updateDayControls);
updateDayControls();
$('prev').onclick=()=>{if(page>0)load(page-1)};
$('next').onclick=()=>{if(page+1<pages)load(page+1)};
$('jumpForm').onsubmit=event=>{event.preventDefault();const number=$('jumpPage').valueAsNumber;if(Number.isInteger(number)&&number>=1&&number<=pages)load(number-1)};

const names={markdown:'Markdown',text:'文本',rich:'富文本',image:'图片',file:'文件',pdf:'PDF',custom:'自定义'};
window.permissionState = data => {
  const ax=data.accessibilityTrusted===true, post=data.postEventAllowed===true, ready=ax&&post;
  const details=`辅助功能：${ax?'已开启':'未开启'}；跨应用输入：${post?'已允许':'未允许'}`;
  const headerBadge=$('permissionState');
  headerBadge.dataset.state=ready?'authorized':'unauthorized';
  headerBadge.textContent=ready?'已授权':'去授权';
  headerBadge.disabled=ready;
  headerBadge.title=ready?details:'点击打开系统辅助功能授权（'+details+'）';
  const settingsBadge=$('permissionSettingsState');
  settingsBadge.dataset.state=ready?'authorized':'unauthorized';
  settingsBadge.textContent=ready?'已授权':'未授权';
  settingsBadge.title=details;
  $('permissionDetails').textContent=details+'。开启授权后，请退出 mac复制工具并重新打开。';
  $('permissionHint').textContent=ready?'跨应用输入已授权':'点击前往系统设置。授权后请退出并重新打开工具';
  $('permissionSettings').textContent=ready?'权限设置':'去授权';
  $('auth').textContent=ready?'输入权限已就绪':'尚未完成输入授权，快捷粘贴暂不可用；历史查看与复制仍可使用。';
};
window.keySettings = data => {
  window.permissionState(data);
  $('guideModifier').textContent=data.scheme==='option'?'Option':'Command';
  $('guideSchemeHint').textContent=data.scheme==='option'?'当前为 Option，可在高级设置切回 Command。':'默认 Command，可在高级设置切换 Option。';
  $('launchAtLogin').checked = data.launchEnabled;
  $('repeatImages').checked = data.repeatImages;
  $('launchStatus').textContent = data.launchStatus;
  const fixed = $('fixedSlots'); fixed.replaceChildren();
  for (const entry of data.fixedSlots || []) {
    const line = document.createElement('div'); line.style.margin = '8px 0';
    const title = document.createElement('span'); title.textContent = `${data.scheme === 'command' ? '⌘' : '⌥'}${'1234567890-='[entry.slot-1]} · ${entry.title} `;
    const clear = document.createElement('button'); clear.textContent = '解除固定'; clear.onclick = () => send('unfixSlot:' + entry.slot);
    line.append(title, clear); fixed.append(line);
  }
  if (!fixed.children.length) fixed.textContent = '尚未固定快捷键';
  for (const scheme of ['command','option']) {const button=$(scheme+'Mode');button.classList.toggle('selected',data.scheme===scheme);button.setAttribute('aria-pressed',String(data.scheme===scheme))}
  $('monitorSwitch').checked = !data.paused;
  $('historyLimit').dataset.accepted = data.historyLimit || 0; if(pendingHistoryLimit===null)$('historyLimit').value = data.historyLimit || 0;
  for (const [id,chosen] of [['richEditable',!data.richImageMode],['richImage',data.richImageMode]]) {$(id).classList.toggle('selected',chosen);$(id).setAttribute('aria-pressed',String(chosen))}
  $('floatingStatus').textContent = data.floatingStatus;
  $('keyStatus').textContent = data.status;
  if (document.activeElement !== $('exclusions')) $('exclusions').value = data.exclusions.join('\n');
  $('excludeLast').textContent = data.externalID ? '排除 ' + data.externalName + ' (' + data.externalID + ')' : '尚无外部应用';
  $('excludeLast').disabled = !data.externalID;
  $('directMode').classList.toggle('selected', !data.clipboardMode);
  $('clipboardMode').classList.toggle('selected', data.clipboardMode);
  for (const wait of [150, 300, 500]) $('wait' + wait).classList.toggle('selected', data.clipboardWait === wait);
  $('diagnostic').textContent = data.diagnostic;
};
window.listFailed=(message,request)=>{
  if(request===listRequest)$('status').textContent=message;
};
window.render=data=>{
if(data.request!==listRequest)return;
if(data.focusID){$('query').value='';$('kind').value='';$('historyDay').value='';updateDayControls()}
if(!data.rows.some(row=>row.id===selectedHistoryID))clearPreview();
setPagination(data.offset/pageSize,Math.ceil(data.matches/pageSize));
const list=$('list');historyLayoutObserver.disconnect();list.replaceChildren();$('status').textContent='';
const mb=(data.bytes/1048576).toFixed(1);
$('count').textContent=pages?`共 ${data.matches} 条 · 第 ${page+1} / ${pages} 页`:'共 0 条';
$('storageSummary').textContent=`本地存储占用：共 ${data.total} 条历史，合计 ${mb} MB`;

if(!data.rows.length){const p=document.createElement('p');p.textContent='暂无匹配记录。复制内容后刷新，或调整搜索条件。';list.append(p)}
for (const row of data.rows) {
  const card = document.createElement('section');
  card.className = 'row'+(row.fixedSlot?' fixed':'')+(selectedHistoryID===row.id?' current':'');
  card.dataset.id = row.id;
  const meta = document.createElement('div');
  meta.className = 'meta';
  for (const text of [row.shortcut || '历史', names[row.kind] || row.kind, new Date(row.copiedAt * 1000).toLocaleString()]) {
    const span = document.createElement('span');
    span.textContent = text;
    meta.append(span);
  }
  const imageStatus = document.createElement('span');
  imageStatus.textContent = row.imagePending ? '图片补全中…' : row.readyImageCount ? `已保存 ${row.readyImageCount} 张图片` : row.imageFailure || '';
  imageStatus.className = 'note';
  meta.append(imageStatus);
  const content = document.createElement('div');
  content.className = 'content';
  content.textContent = row.preview;
  const actions = document.createElement('div');
  actions.className = 'actions';
  const fix = document.createElement('button');
  fix.textContent = row.fixedSlot ? '解除固定' : row.currentSlot ? '固定当前快捷键' : '前12条可固定';
  fix.disabled = !row.fixedSlot && !row.currentSlot;
  fix.onclick = () => row.fixedSlot ? send('unfixSlot:' + row.fixedSlot) : send('fixCurrent',row.id);
  actions.append(fix);
  for (const [label, action] of [['预览','preview'], ['复制','copy'], ['移到第1条','pin'], ['删除','delete']]) {
    const button = document.createElement('button');
    button.textContent = label;
    button.onclick = () => {
      if (action === 'delete' && button.dataset.confirmed !== 'yes') {button.dataset.confirmed='yes';button.textContent='确认删除';const cancel=document.createElement('button');cancel.textContent='取消';cancel.onclick=()=>{button.dataset.confirmed='';button.textContent='删除';cancel.remove()};button.after(cancel);return;}
      send(action, row.id);
    };
    actions.append(button);
  }
  const thumbnail = document.createElement('img');
  thumbnail.className = 'thumb'; thumbnail.hidden = true; thumbnail.alt = '历史图片缩略图，点击预览';
  thumbnail.onclick = () => send('preview', row.id);
  const imageState = document.createElement('div'); imageState.className = 'image-state';
  imageState.textContent = row.kind === 'image' ? '正在加载图片预览…' : '';
  const files = fileList(row.files || []);
  card.append(meta, thumbnail, imageState, files, content, actions);
  if (row.kind === 'file' && (row.files || []).length) content.hidden = true;
  list.append(card);
  historyLayoutObserver.observe(card);
}
if(data.focusID)window.focusHistory(data.focusID,true);else alignPreview();
};
window.setThumbnail=(id,url)=>{const card=Array.from($('list').children).find(x=>x.dataset.id===id);if(!card)return;const image=card.querySelector('.thumb');image.hidden=!url;if(url)image.src=url;card.querySelector('.image-state').textContent=url?'':card.querySelector('.content').textContent==='图片'?'图片预览不可用，仍可尝试复制原内容。':''};
function fileList(files){const list=document.createElement('div');list.className='file-list';for(const file of files){const entry=document.createElement('div');entry.className='file-entry';const icon=document.createElement('img');icon.className='file-icon';icon.alt=file.typeLabel+' 文件类型图标';if(file.icon)icon.src=file.icon;else icon.hidden=true;const label=document.createElement('div');label.className='file-name';label.textContent=file.name+' · '+file.typeLabel;entry.append(icon,label);list.append(entry)}return list}
window.preview=(text,urls,files,id,request)=>{
  if(request!==listRequest || id!==selectedHistoryID)return;
  $('previewFiles').replaceChildren(fileList(files));
  $('preview').textContent=files.length?'文件引用，复制后可在支持文件的目标应用中粘贴。':text;
  const pictures=$('pictures');
  pictures.replaceChildren();
  for(const url of urls){
    const img=document.createElement('img');
    img.src=url;img.alt='历史图片预览，点击放大';img.className='preview-image';
    img.onclick=()=>{$('zoomImage').src=url;$('zoom').showModal()};
    pictures.append(img);
  }
};

</script></html>
"""#
}
