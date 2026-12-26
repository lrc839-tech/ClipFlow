import AppKit
import ClipFlowCore

/// Snapshot window order before adding our own panel. Query only bounds, never AX values.
private struct CaptureTarget {
    let pid: pid_t
    let rect: CGRect

    static func visibleWindows() -> [Self] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]]
        return (rows ?? []).compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation:raw), frame.width > 8, frame.height > 8 else { return nil }
            return Self(pid:pid,rect:frame)
        }
    }

    func regions(at point: CGPoint) -> [CGRect] {
        guard AXIsProcessTrusted(), pid != getpid() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&hit) == .success else { return [] }
        var result = [CGRect]()
        for _ in 0..<6 {
            guard let element = hit else { break }
            func attribute(_ key:String) -> CFTypeRef? {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(element,key as CFString,&value)
                return value
            }
            var origin = CGPoint.zero, size = CGSize.zero
            if let a = attribute(kAXPositionAttribute), let b = attribute(kAXSizeAttribute),
               CFGetTypeID(a) == AXValueGetTypeID(), CFGetTypeID(b) == AXValueGetTypeID(),
               AXValueGetValue(a as! AXValue,.cgPoint,&origin), AXValueGetValue(b as! AXValue,.cgSize,&size) {
                let r = CGRect(origin:origin,size:size).intersection(rect)
                if r.contains(point), r.width >= 36, r.height >= 18 { result.append(r); break }
            }
            guard let parent = attribute(kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            hit = (parent as! AXUIElement)
        }
        return result
    }
}

@MainActor final class CaptureView: NSView, NSTextFieldDelegate {
    var cancel: () -> Void = {}
    var copy: (PasteboardSnapshot) -> Void = { _ in }
    private enum Mode { case select, box, text }
    private enum Drag { case fresh, move, resize(Int), box }
    private var drag: Drag?
    private var origin = CGPoint.zero
    private var original = CGRect.zero
    private var selection = CGRect.zero
    private var locked = false
    private var mode = Mode.select
    private var marks = [CaptureMark]()
    private var draft: CGRect?
    private let image: CGImage
    private let desktop: NSImage
    private let windows: [CaptureTarget]
    private let offset: CGPoint
    private let tools = NSStackView()
    private var field: NSTextField?
    private var hint = "单击选区 · 拖动框选 · 空格切换窗口 · Esc 取消"
    private var onlyWindow = false
    private var work: Task<Void,Never>?
    private var hoverTask: Task<Void,Never>?
    private var token = UUID()
    private let lookup = DispatchQueue(label:"ClipFlow.capture.bounds",qos:.userInitiated)
    private var lookupBusy = false
    private let accent = NSColor.systemBlue

    init(image: CGImage, screen:NSScreen, useWindowLookup: Bool = true) {
        self.image = image
        desktop = NSImage(cgImage:image,size:screen.frame.size)
        windows = useWindowLookup ? CaptureTarget.visibleWindows() : []
        offset = CGPoint(x:screen.frame.minX,y:(NSScreen.screens.first?.frame.maxY ?? 0)-screen.frame.maxY)
        super.init(frame:CGRect(origin:.zero,size:screen.frame.size))
        tools.orientation = .horizontal
        tools.spacing = 4
        tools.edgeInsets = NSEdgeInsets(top:6,left:7,bottom:6,right:7)
        tools.wantsLayer = true
        tools.layer?.backgroundColor = NSColor(white:0.1,alpha:0.96).cgColor
        tools.layer?.cornerRadius = 11
        tools.appearance = NSAppearance(named:.darkAqua)
        for (i,label) in ["选区","红框","文字","撤销","提取文字","取消","复制图片"].enumerated() {
            let button = NSButton(title:label,target:self,action:#selector(action(_:)))
            button.tag = i
            button.bezelStyle = .rounded
            button.contentTintColor = i == 1 ? .systemRed : nil
            if i == 6 { button.bezelColor = .systemBlue }
            tools.addArrangedSubview(button)
        }
        addSubview(tools)
        tools.isHidden = true
        NotificationCenter.default.addObserver(self,selector:#selector(screenChanged),
            name:NSApplication.didChangeScreenParametersNotification,object:nil)
    }
    required init?(coder:NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
    @objc private func screenChanged() { cancel() }
    override func viewWillMove(toWindow newWindow:NSWindow?) {
        if newWindow == nil { work?.cancel(); hoverTask?.cancel(); token = UUID() }
        super.viewWillMove(toWindow:newWindow)
    }
    private func local(_ r:CGRect) -> CGRect {
        CGRect(x:r.minX-offset.x,y:bounds.height+offset.y-r.maxY,width:r.width,height:r.height)
    }
    func hover(_ p:CGPoint) {
        guard !locked, drag == nil else { return }
        hoverTask?.cancel()
        token = UUID()
        let point = CGPoint(x:p.x+offset.x,y:bounds.height-p.y+offset.y)
        let target = windows.first { $0.rect.contains(point) }
        selection = target.map { local($0.rect).intersection(bounds) } ?? bounds
        needsDisplay = true
        guard !onlyWindow, let target else { return }
        let id = token
        hoverTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds:55_000_000)
            while self?.lookupBusy == true && !Task.isCancelled {
                try? await Task.sleep(nanoseconds:30_000_000)
            }
            guard !Task.isCancelled, let queue = self?.lookup else {return}
            self?.lookupBusy = true
            queue.async {
                let regions = target.regions(at:point)
                DispatchQueue.main.async { [weak self] in
                    self?.lookupBusy = false
                    guard let self, self.token == id, !self.locked, self.drag == nil else {return}
                    self.selection = Screenshot.suggested(at:p,bounds:self.bounds,candidates:(regions + [target.rect]).map(self.local))
                    self.needsDisplay = true
                }
            }
        }
    }
    override func mouseMoved(with event:NSEvent) { hover(event.locationInWindow) }
    private func corners(_ r:CGRect) -> [CGPoint] {
        [CGPoint(x:r.minX,y:r.minY),CGPoint(x:r.maxX,y:r.minY),
         CGPoint(x:r.minX,y:r.maxY),CGPoint(x:r.maxX,y:r.maxY)]
    }
    override func draw(_ dirtyRect:NSRect) {
        desktop.draw(in:bounds)
        NSColor.black.withAlphaComponent(0.48).setFill()
        let mask = NSBezierPath(rect:bounds)
        mask.append(NSBezierPath(rect: selection))
        mask.windingRule = .evenOdd
        mask.fill()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect:selection).addClip()
        if case .move = drag {
            NSGraphicsContext.current?.cgContext.translateBy(x:selection.minX-original.minX,y:selection.minY-original.minY)
        }
        marks.forEach { $0.draw() }
        if let draft { CaptureMark.box(draft).draw() }
        NSGraphicsContext.restoreGraphicsState()
        accent.setStroke()
        let border = NSBezierPath(rect:selection.insetBy(dx:0.8,dy:0.8))
        border.lineWidth = 1.6
        border.stroke()
        if locked && mode == .select {
            NSColor.white.setFill()
            for pt in corners(selection) {
                let grip = NSBezierPath(ovalIn:CGRect(x:pt.x-4,y:pt.y-4,width:8,height:8))
                grip.fill(); grip.stroke()
            }
        }
        let px = Screenshot.pixels(selection,canvas:bounds.size,image:CGSize(width:image.width,height:image.height))
        guard !px.isEmpty else {return}
        let caption = "\(Int(px.width)) × \(Int(px.height))   " + hint
        let text = NSAttributedString(string:caption,attributes:[.font:NSFont.systemFont(ofSize:13,weight:.medium),.foregroundColor:NSColor.white])
        let size = text.size()
        var label = CGRect(x:max(4,min(selection.minX,bounds.width-size.width-24)),
                           y:max(4,min(selection.maxY+6,bounds.height-34)),width:size.width+20,height:28)
        if !tools.isHidden && label.intersects(tools.frame) { label.origin.y = max(2,tools.frame.minY-32) }
        NSColor(white:0.08,alpha:0.89).setFill()
        NSBezierPath(roundedRect:label,xRadius:7,yRadius:7).fill()
        text.draw(at:CGPoint(x:label.minX+10,y:label.midY-size.height/2))
    }
    func showHint(_ message:String) { hint = message; needsDisplay = true }
    private func refresh() {
        needsDisplay = true
        tools.isHidden = !locked || drag != nil
        guard !tools.isHidden else {return}
        for case let b as NSButton in tools.arrangedSubviews {
            b.isEnabled = b.tag == 5 || (work == nil && (b.tag != 3 || !marks.isEmpty || field != nil))
            if b.tag < 3 { b.bezelColor = b.tag == (mode == .box ? 1 : mode == .text ? 2 : 0) ? accent : nil }
        }
        let size = tools.fittingSize
        let y = selection.minY > size.height+12 ? selection.minY-size.height-7 :
            min(bounds.height-size.height-6,selection.maxY+7)
        tools.frame = CGRect(x:max(4,min(bounds.width-size.width-4,selection.maxX-size.width)),y:y,width:size.width,height:size.height)
    }
    override func mouseDown(with event:NSEvent) {
        guard work == nil else {return}
        commitText()
        window?.makeFirstResponder(self)
        let p = event.locationInWindow
        origin = p
        original = selection
        token = UUID()
        if !locked {
            drag = .fresh
        } else if mode == .select, let index = corners(selection).firstIndex(where:{ hypot($0.x-p.x,$0.y-p.y)<10 }) {
            drag = .resize(index)
        } else if selection.contains(p) {
            switch mode {
            case .select: drag = .move
            case .box: drag = .box
            case .text:
                guard selection.width >= 48, selection.height >= 26 else {showHint("请扩大选区再添加文字");return}
                let x = min(p.x,selection.maxX-48)
                let y = min(max(p.y-14,selection.minY),selection.maxY-26)
                let editor = NSTextField(frame:CGRect(x:x,y:y,width:min(360,selection.maxX-x),height:26))
                editor.font = .systemFont(ofSize:20,weight:.semibold)
                editor.textColor = .systemRed
                editor.delegate = self
                editor.isBordered = false
                editor.focusRingType = .none
                editor.usesSingleLineMode = true
                field = editor
                addSubview(editor)
                window?.makeFirstResponder(editor)
            }
        } else if marks.isEmpty { drag = .fresh }
        refresh()
    }
    override func mouseDragged(with event:NSEvent) {
        guard let drag else {return}
        let pt = event.locationInWindow
        let p = CGPoint(x:max(0,min(bounds.width,pt.x)),y:max(0,min(bounds.height,pt.y)))
        switch drag {
        case .fresh: selection = Screenshot.rect(origin,p)
        case .resize(let index): selection = Screenshot.rect(corners(original)[3-index],p)
        case .move:
            selection.origin.x = max(0,min(bounds.width-original.width,original.minX+p.x-origin.x))
            selection.origin.y = max(0,min(bounds.height-original.height,original.minY+p.y-origin.y))
        case .box:
            let r = Screenshot.rect(origin,p).intersection(selection)
            draft = r.width >= 5 && r.height >= 5 ? r : nil
        }
        needsDisplay = true
    }
    override func mouseUp(with event:NSEvent) {
        guard let drag else {return}
        if case .fresh = drag, hypot(event.locationInWindow.x-origin.x,event.locationInWindow.y-origin.y)<4 {selection = original}
        self.drag = nil
        if case .move = drag {
            let dx = selection.minX - original.minX, dy = selection.minY - original.minY
            marks = marks.map { mark in
                switch mark {
                case .box(let r): return .box(r.offsetBy(dx:dx,dy:dy))
                case .text(let t,let pt): return .text(t,CGPoint(x:pt.x+dx,y:pt.y+dy))
                }
            }
        }
        if let draft { marks.append(.box(draft)); self.draft = nil }
        if selection.width < 4 || selection.height < 4 {selection = original}
        guard !selection.isEmpty else {hover(event.locationInWindow);return}
        locked = true
        updateHint()
        refresh()
    }
    private func updateHint() {
        showHint(mode == .select ? "拖动调整选区 · 回车复制图片" : mode == .box ? "在选区内拖动绘制红框" : "点击添加文字 · 回车确认")
    }
    private func commitText() {
        guard let editor = field else {return}
        field = nil
        let text = editor.stringValue
        if !text.isEmpty {marks.append(.text(text,editor.frame.origin))}
        editor.removeFromSuperview()
        refresh()
    }
    func controlTextDidEndEditing(_ obj:Notification) { commitText() }
    func control(_ control:NSControl,textView:NSTextView,doCommandBy selector:Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {field?.stringValue = ""}
        else if selector != #selector(NSResponder.insertNewline(_:)) {return false}
        commitText()
        window?.makeFirstResponder(self)
        return true
    }
    override func keyDown(with event:NSEvent) {
        if event.keyCode == 53 { cancel(); return }
        guard work == nil, drag == nil else {return}
        if !locked && event.keyCode == 49 {
            onlyWindow.toggle()
            hover(window?.mouseLocationOutsideOfEventStream ?? .zero)
        } else if locked {
            if event.keyCode == 36 || (event.modifierFlags.contains(.command) && event.keyCode == 8) { export(false) }
            if event.modifierFlags.contains(.command) && event.keyCode == 6 { _ = marks.popLast();refresh() }
        }
    }
    @objc private func action(_ sender:NSButton) {
        commitText()
        window?.makeFirstResponder(self)
        switch sender.tag {
        case 0: mode = .select
        case 1: mode = .box
        case 2: mode = .text
        case 3: _ = marks.popLast()
        case 4: export(true);return
        case 5: cancel();return
        default: export(false);return
        }
        updateHint()
        refresh()
    }
    private func export(_ ocr:Bool) {
        guard locked, work == nil,
              let part = Screenshot.render(image,canvas:bounds.size,selection:selection,marks:ocr ? [] : marks)
        else { showHint("无法读取选区，请重新框选");return }
        if !ocr {
            guard let png = NSBitmapImageRep(cgImage:part).representation(using:.png,properties:[:]) else {
                showHint("图片生成失败");return
            }
            copy(.init(items:[.init(representations:["public.png":png])]))
            return
        }
        showHint("正在识别原图文字…")
        work = Task { [weak self] in
            let result = try? await Screenshot.recognize(part)
            guard let self, !Task.isCancelled, self.window != nil else {return}
            self.work = nil
            self.refresh()
            guard let result, !result.isEmpty else { self.showHint("未识别到文字，请调整选区");return }
            self.copy(.text(result))
        }
        refresh()
    }
}
