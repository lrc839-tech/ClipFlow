#!/usr/bin/env swift
// swift scripts/test-themes.swift Sources/ClipFlowApp/HistoryUI /tmp/theme-snapshots
// Standalone WKWebView, ephemeral website data, and a recording-only native bridge.
import AppKit
import WebKit

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

@MainActor final class ThemeSmoke: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let themes = [("light", "简洁白"),
                  ("dark", "简洁黑"), ("gold", "雾金")]
    let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1080, height: 760),
                          styleMask: .borderless, backing: .buffered, defer: false)
    let view: WKWebView
    var loaded = false
    var selections = [String]()
    var captureRequests = [String]()
    var errors = [String]()

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let trap = """
        for (const type of ['error', 'unhandledrejection']) {
          addEventListener(type, e => window.webkit.messageHandlers.history.postMessage(
            {action:'error', value:String(e.message || e.reason) + ' line ' + e.lineno}));
        }
        """
        config.userContentController.addUserScript(WKUserScript(source: trap, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        view = WKWebView(frame: window.contentView!.bounds, configuration: config)
        super.init()
        config.userContentController.add(self, name: "history")
        view.navigationDelegate = self
        window.contentView = view
        window.appearance = NSAppearance(named: .aqua)
        window.ignoresMouseEvents = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        let value = body["value"] as? String ?? ""
        switch body["action"] as? String {
        case "theme": selections.append(value)
        case "captureKey": captureRequests.append(value)
        case "error": errors.append(value)
        default: break
        }
    }

    func js(_ source: String, _ args: [String: Any] = [:]) async throws {
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                view.callAsyncJavaScript(source, arguments: args, in: nil, in: .page) { result in
                    done.resume(with: result.map { _ in () })
                }
            }
        } catch {
            let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
            throw Failure("JavaScript: \(message ?? error.localizedDescription)")
        }
        if !errors.isEmpty { throw Failure(errors.joined(separator: "\n")) }
    }

    func capture(_ name: String, into directory: URL) async throws {
        // Render at exactly one pixel per point on both Retina and non-Retina Macs.
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        let image = try await view.takeSnapshot(configuration: config)
        let rect = view.bounds
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let bitmap = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure("Cannot draw \(name)") }
        bitmap.interpolationQuality = .high
        bitmap.draw(cg, in: rect)
        guard let pixels = bitmap.makeImage(),
              let data = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
        else { throw Failure("Cannot encode \(name)") }
        try data.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
        print("PASS \(name) \(pixels.width)×\(pixels.height)")
    }

    func run(_ folder: URL, output: URL) async throws {
        guard folder.resolvingSymlinksInPath().path != output.resolvingSymlinksInPath().path else {
            throw Failure("Use a separate output directory, not HistoryUI")
        }
        func read(_ name: String) throws -> String {
            try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        }
        let menu = themes.map { ["id": $0.0, "title": $0.1] }
        let json = String(decoding: try JSONEncoder().encode(menu), as: UTF8.self)
        let script = try read("app.js").replacingOccurrences(of: "/*__THEMES__*/", with: json)
        let html = try read("index.html")
            .replacingOccurrences(of: "__THEME__", with: "gold")
            .replacingOccurrences(of: "/*__STYLE__*/", with: read("style.css"))
            .replacingOccurrences(of: "/*__SCRIPT__*/", with: script)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            view.configuration.userContentController.removeScriptMessageHandler(forName: "history")
        }
        view.loadHTMLString(html, baseURL: nil)
        for _ in 0..<200 where !loaded { try await Task.sleep(nanoseconds: 50_000_000) }
        guard loaded else { throw Failure("Page load timed out") }
        try await js(Self.fixture)
        for (id, _) in [themes.last!] + themes.dropLast() {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(id + ".png"))
            try await js("window.themeArtwork(id, src)", ["id": id, "src": "data:image/png;base64," + bytes.base64EncodedString()])
        }
        try await js("""
        check(document.documentElement.dataset.theme==='gold', 'initial theme');
        $('themeButton').click();
        check(!$('themeMenu').hidden && [...document.querySelectorAll('#themeMenu button[data-theme]')].map(b=>b.dataset.theme).join(',')==='light,dark,gold', 'menu');
        document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));
        check($('themeMenu').hidden && $('themeButton').getAttribute('aria-expanded')==='false', 'Escape closes menu');
        """)
        for (id, title) in themes {
            window.appearance = NSAppearance(named: id == "dark" ? .darkAqua : .aqua)
            try await js(Self.select, ["id": id, "title": title])
            try await Task.sleep(nanoseconds: 300_000_000)
            try await js(Self.checkLayout, ["width": 1080, "height": 760])
            guard selections.last == id else { throw Failure("Missing native theme message for \(id)") }
            try await capture(id, into: output)
            if id == "light" {
                try await js("$('themeButton').click(); await Promise.all([...document.querySelectorAll('#themeMenu img')].map(i=>i.decode()))")
                try await capture("menu", into: output)
                try await js("""
                    document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true}));
                    check(document.activeElement.dataset.theme==='dark','keyboard navigation');
                    document.querySelector('main').dispatchEvent(new Event('pointerdown',{bubbles:true}));
                    check($('themeMenu').hidden, 'outside click closes menu');
                """)
            }
            if id == "dark" {
                try await js(Self.checkDialog)
                try await capture("settings", into: output)
                guard captureRequests == ["2:Z", "0:A"] else { throw Failure("Capture shortcut requests failed") }
                try await js("$('advanced').querySelector('.close').click(); check(!$('advanced').open,'settings closed')")
            }
        }
        guard selections == themes.map({ $0.0 }) else { throw Failure("Unexpected theme messages: \(selections)") }
        window.setContentSize(NSSize(width: 660, height: 510))
        try await Task.sleep(nanoseconds: 300_000_000)
        for (id, title) in themes {
            window.appearance = NSAppearance(named: id == "dark" ? .darkAqua : .aqua)
            try await js(Self.select, ["id": id, "title": title])
            try await js(Self.checkLayout, ["width": 660, "height": 510])
            try await capture(id == "gold" ? "narrow" : "narrow-" + id, into: output)
        }
        try await js("""
        $('expand').click();
        check($('zoom').open && $('zoomBody').querySelector('img').src===window.expectedImage, 'expand image');
        $('zoom').close();
        const previous=$('list').children[1].dataset.id;
        const textRow=$('list').children[0];
        textRow.querySelector('.openRow').click();
        window.preview('<b>literal</b>',[],[],textRow.dataset.id,0);
        window.preview('stale',[],[],previous,0);
        check($('preview').textContent==='<b>literal</b>' && !$('preview').children.length, 'plain text and stale preview');
        $('delete').click();
        check($('removeDialog').open, 'delete needs confirmation');
        $('removeDialog').querySelector('button').click();
        check(!$('removeDialog').open,'cancel delete');
        $('list').children[2].querySelector('.openRow').click();
        check($('fix').textContent==='解除固定','fixed selection');
        window.preview('图文',Array(5).fill(window.expectedImage),[],$('list').children[2].dataset.id,0);
        await Promise.all([...document.querySelectorAll('#pictures img')].map(i=>i.decode()));
        check($('previewScroll').scrollHeight>$('previewScroll').clientHeight,'multi-image scroll');
        $('list').children[3].querySelector('.openRow').click();
        window.preview('',[],[{name:'设计规范.pdf',typeLabel:'PDF'}],$('list').children[3].dataset.id,0);
        check($('previewFiles').textContent.includes('设计规范.pdf') && !$('pictures').children.length,'file preview');
        window.render({request:0,offset:0,total:6,bytes:0,matches:0,rows:[]});
        check($('list').querySelector('.empty') && $('copy').disabled && $('fix').disabled && $('delete').disabled,'empty search');
        """)
        print("PASS zoom, async preview guards, delete cancellation, fixed slots, multi-image scroll, files, empty state")
    }

    static let fixture = #"""
    window.check=(condition,reason)=>{if(!condition) throw new Error(reason)};
    check(document.querySelector('.brand b').textContent==='Mac 复制工具', 'product name');
    check(document.title.startsWith('Mac 复制工具') && document.querySelector('#advanced').textContent.includes('退出 Mac 复制工具'), 'window and quit labels');
    window.permissionState({accessibilityTrusted:true,postEventAllowed:false});
    check($('permissionState').dataset.state==='unauthorized' && !$('permissionState').disabled,'permission required');
    window.keySettings({
      scheme:'command',enabled:true,status:'Command 已接管 12/12',exclusions:[],externalID:'',externalName:'',
      clipboardMode:false,clipboardWait:150,diagnostic:'',accessibilityTrusted:true,postEventAllowed:true,
      repeatImages:true,launchEnabled:true,paused:false,historyLimit:0,richImageMode:true,
      captureKey:'0:A',captureModifiers:['Option','Control','Option + Shift'],captureStatus:'Option + A 已注册',floatingStatus:'Control+Shift+C 已注册',launchStatus:'已开启',fixedSlots:[{slot:3,title:'项目周报模板'}]
    });
    const rows=[['text','下周三下午三点开会，记得带上设计稿。'],['image','图片'],['rich','项目周报模板'],
      ['file','设计规范.pdf'],['markdown','# 周末徒步路线'],['text','别忘了带相机和水。']].map(([kind,preview],i)=>({
      id:'00000000-0000-4000-8000-00000000000'+(i+1),kind,preview,currentSlot:i+1,fixedSlot:i===2?3:0,
      shortcut:'⌘'+(i+1)+(i===2?' 📌固定':''),copiedAt:Date.now()/1000-600*i,
      files:i===3?[{typeLabel:'PDF',name:preview,icon:''}]:[],imagePending:false,imageFailure:'',readyImageCount:0
    }));
    window.render({rows,total:rows.length,matches:rows.length,offset:0,bytes:573660,request:0,focusID:''});
    check(document.querySelectorAll('#list .row').length===rows.length,'render rows');
    const c=document.createElement('canvas'); c.width=480; c.height=260;
    const g=c.getContext('2d'), sky=g.createLinearGradient(0,0,0,260);
    ['#487497','#fec09e','#5e829b'].forEach((color,i)=>sky.addColorStop(i/2,color));
    g.fillStyle=sky;g.fillRect(0,0,480,260);g.fillStyle='#fff3ca';g.beginPath();g.arc(315,125,51,0,2*Math.PI);g.fill();
    g.fillStyle='#314c60';g.fill(new Path2D('M0 144L106 69 215 141 246 126 362 176 480 113V195H0Z'));
    g.fillStyle='#244257';g.fill(new Path2D('M0 132L136 168 191 181 255 164 342 195 480 127V205H0Z'));
    const openings=document.querySelectorAll('#list .row .openRow');
    openings[0].click();
    window.preview(rows[0].preview,[],[],rows[0].id,0);
    check($('preview').textContent===rows[0].preview, 'text preview');
    window.expectedImage=c.toDataURL();
    window.setThumbnail(rows[1].id,window.expectedImage);
    openings[1].click();
    window.preview('',[window.expectedImage],[],rows[1].id,0);
    await document.querySelector('#pictures img').decode();
    """#

    static let select = #"""
    $('query').value='设计';$('kind').value='text';$('historyDay').value='2026-01-01';
    $('themeButton').click();
    const choice=Array.from(document.querySelectorAll('#themeMenu button[data-theme]')).find(b=>b.dataset.theme===id);
    check(choice && !choice.hidden && choice.textContent.includes(title), 'menu choice '+id);
    choice.click();
    check(document.documentElement.dataset.theme===id && $('themeMenu').hidden, 'selected theme '+id);
    check(choice.getAttribute('aria-checked')==='true' && document.querySelectorAll('#themeMenu [aria-checked="true"]').length===1,
          'selection indicator '+id);
    check($('themeName').textContent===title && choice.querySelector('img').src===$('banner').src,'theme artwork '+id);
    check($('query').value==='设计' && $('kind').value==='text' && $('historyDay').value==='2026-01-01','preserve filters '+id);
    $('query').value='';$('kind').value='';$('historyDay').value='';
    await $('banner').decode();
    """#

    static let checkLayout = #"""
    check(innerWidth===width && innerHeight===height, 'viewport was '+innerWidth+'×'+innerHeight);
    check($('permissionState').dataset.state==='authorized' && $('permissionState').disabled, 'authorized state');
    const brand=document.querySelector('.brand b');
    check(brand.getBoundingClientRect().height<=parseFloat(getComputedStyle(brand).lineHeight)+1, 'product name should fit on one line');
    check($('banner').naturalWidth>0 && $('banner').getBoundingClientRect().height>0,'theme image visible');
    const pic=document.querySelector('#pictures img');
    check(pic?.src===window.expectedImage && pic.naturalWidth===480,'image preview preserved');
    check(document.querySelectorAll('#list .row')[1].classList.contains('current'),'second row still selected');
    check(document.querySelectorAll('#list .row').length===6,'history preserved');
    for(const el of document.querySelectorAll('html,body,header,#historyFilters,.layout,#list,#actions')) {
      check(el.scrollWidth<=el.clientWidth+1, (el.id||el.tagName)+' overflow '+el.scrollWidth+'/'+el.clientWidth);
    }
    """#

    static let checkDialog = #"""
    $('advancedButton').click();
    const dialog=$('advanced'), css=getComputedStyle(dialog);
    check(dialog.open, 'advanced settings opened');
    check($('captureMods').value==='0' && $('captureLetter').value==='A' && $('captureLetter').options.length===26,'default capture shortcut');
    $('captureMods').value='2'; $('captureLetter').value='Z'; $('saveCapture').click();
    $('resetCapture').click(); $('captureMods').value='0'; $('captureLetter').value='A';

    const rgb=color=>color.match(/[\d.]+/g).slice(0,3).map(Number).reduce((a,b)=>a+b)/3;
    check(rgb(css.backgroundColor)<120 && rgb(css.color)>140,'dark dialog '+css.backgroundColor+' '+css.color);
    check(dialog.scrollWidth<=dialog.clientWidth+1,'advanced settings overflow');

    """#
}

guard CommandLine.arguments.count == 3 else {
    print("Usage: swift scripts/test-themes.swift <HistoryUI> <output-directory>")
    exit(2)
}
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    do {
        try await ThemeSmoke().run(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true),
                                   output: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
        exit(0)
    } catch {
        print("FAIL \(error)")
        exit(1)
    }
}
app.run()
