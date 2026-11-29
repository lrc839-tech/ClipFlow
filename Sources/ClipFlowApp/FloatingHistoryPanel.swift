import AppKit
import Carbon
import ClipFlowCore

private final class HistoryHoverButton: NSButton {
    var onHover: ((Bool) -> Void)?
    private var hoverTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect:.zero,
            options:[.mouseEnteredAndExited,.mouseMoved,.activeAlways,.inVisibleRect,.enabledDuringMouseDrag], owner:self)
        addTrackingArea(tracking)
        hoverTracking = tracking
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func mouseMoved(with event: NSEvent) { onHover?(true) }
}

@MainActor final class FloatingHistoryPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var stack: NSStackView?
    private var buttons: [HistoryHoverButton] = []
    private var heights: [NSLayoutConstraint] = []
    private var hovered: Int?
    private var hoverTimer: Timer?
    private var ids: [UUID?] = Array(repeating:nil,count:12)
    private var titles = Array(repeating:"空",count:12)
    private var images: [NSImage?] = Array(repeating:nil,count:12)
    private var imageRatios: [CGFloat] = Array(repeating:1,count:12)
    var onSelect: ((UUID,Int) -> Void)?
    var isVisible: Bool { panel?.isVisible ?? false }
    var hoveredSlot: Int? { hovered.map { $0+1 } }
    var onHoverChange: (() -> Void)?

    func hide() {
        hoverTimer?.invalidate(); hoverTimer=nil
        panel?.orderOut(nil)
    }

    func toggle() {
        if let panel, panel.isVisible {
            hide(); return
        }
        if panel == nil { build() }
        setHovered(nil, animated:false)
        panel?.orderFrontRegardless()
        // A nonactivating panel may not receive mouse-moved events while another
        // app owns focus. Poll only the pointer position while this panel is visible.
        // No global event tap, key logging, or extra permission is involved.
        hoverTimer?.invalidate()
        let timer=Timer(timeInterval:1.0/30,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.resolveMousePosition() }
        }
        hoverTimer=timer
        RunLoop.main.add(timer,forMode:.common)
        resolveMousePosition()
    }

    private func build() {
        let frame = (NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation,$0.frame,false)
        } ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:1440,height:900)
        let width = min(480,max(280,frame.width/4))
        let height = max(240,frame.width*frame.height/15/width)
        let panel = NSPanel(contentRect:NSRect(x:frame.maxX-width-20,
            y:frame.maxY-height-70,width:width,height:height),
            styleMask:[.titled,.closable,.nonactivatingPanel,.fullSizeContentView],
            backing:.buffered,defer:false)
        panel.title = "复制历史 · Control+Shift+C"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.alphaValue = 0.86
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.setFrameAutosaveName("MacCopyOverlay")
        let material = NSVisualEffectView()
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        panel.contentView = material
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo:material.leadingAnchor,constant:10),
            stack.trailingAnchor.constraint(equalTo:material.trailingAnchor,constant:-10),
            stack.topAnchor.constraint(equalTo:material.topAnchor,constant:26),
            stack.bottomAnchor.constraint(equalTo:material.bottomAnchor,constant:-8)
        ])
        for index in 0..<12 {
            let button = HistoryHoverButton(title:"",target:self,action:#selector(select(_:)))
            button.tag = index+1
            button.isBordered = false
            button.alignment = .left
            button.cell?.lineBreakMode = .byTruncatingTail
            button.cell?.usesSingleLineMode = true
            button.imagePosition = .imageLeft
            button.imageScaling = .scaleProportionallyDown
            button.setContentHuggingPriority(.defaultLow,for:.horizontal)
            button.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            button.onHover = { [weak self] entered in
                guard let self else { return }
                if entered, self.hovered != index { self.setHovered(index) }
                else if self.hovered == index { self.resolveMousePosition() }
            }
            stack.addArrangedSubview(button)
            let height = button.heightAnchor.constraint(equalToConstant:16)
            NSLayoutConstraint.activate([button.widthAnchor.constraint(equalTo:stack.widthAnchor),height])
            heights.append(height)
            buttons.append(button)
        }
        self.panel = panel
        self.stack = stack
        refreshButtons()
        setHovered(nil,animated:false)
    }

    func update(_ records: [HistoryRecord?], scheme: HotKeyScheme,
                fixed: Set<Int>, thumbnails: [UUID:NSImage]) {
        ids = records.map { $0?.id }
        titles = records.enumerated().map { index,record in
            let summary = record?.snapshot.summary.replacingOccurrences(of:"\n",with:" ↵ ") ?? "空"
            return "\(scheme.symbol)\(HotKeyService.labels[index]) \(fixed.contains(index+1) ? "📌 " : "")\(summary.prefix(90))"
        }
        images = records.map { record in
            record.flatMap { thumbnails[$0.id]?.copy() as? NSImage }
        }
        imageRatios = images.map { image in guard let image, image.size.height > 0 else { return 1 }; return image.size.width/image.size.height }
        refreshButtons()
        setHovered(hovered,animated:false)
    }

    private func refreshButtons() {
        for index in buttons.indices {
            buttons[index].title = titles[index]
            buttons[index].toolTip = titles[index]+" · 点击在设置中定位并预览"
            buttons[index].isEnabled = ids[index] != nil
            buttons[index].image = images[index]
        }
    }

    private func resolveMousePosition() {
        guard let panel else { return }
        let point = panel.convertPoint(fromScreen:NSEvent.mouseLocation)
        let index = buttons.firstIndex { button in
            button.bounds.contains(button.convert(point,from:nil))
        }
        if index != hovered { setHovered(index) }
    }

    func windowWillClose(_ notification: Notification) {
        hoverTimer?.invalidate(); hoverTimer=nil
    }

    private func setHovered(_ index: Int?, animated: Bool = true) {
        guard let panel, let stack else { return }
        let changed = hovered != index
        hovered = index
        // Content coordinates include the transparent title bar. Spacing is 11pt.
        let available = max(0,(panel.contentView?.bounds.height ?? 240)-26-8-11)
        let sizes = FloatingPanelLayout.rowHeights(available:available,hovered:index)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.16 : 0
            context.allowsImplicitAnimation = animated
            for row in buttons.indices {
                heights[row].constant = sizes[row]
                let distance = index.map { abs(row-$0) }
                let focused = distance == 0
                buttons[row].font = .systemFont(ofSize:focused ? 18 : distance == 1 ? 12 : index == nil ? 11 : 10,
                    weight:focused ? .medium : .regular)
                buttons[row].cell?.usesSingleLineMode = !focused
                buttons[row].cell?.wraps = focused
                let imageSize: CGFloat = focused ? min(64,sizes[row]-6) : 14
                let ratio = imageRatios[row]
                let height = min(imageSize,imageSize*1.5/max(ratio,0.01))
                images[row]?.size = NSSize(width:height*ratio,height:height)
                buttons[row].needsDisplay = true
            }
            stack.superview?.layoutSubtreeIfNeeded()
        }
        if changed { onHoverChange?() }
    }

    @objc private func select(_ sender: NSButton) {
        let index = sender.tag-1
        if ids.indices.contains(index), let id = ids[index] { onSelect?(id,index+1) }
    }
}

final class FloatingToggleHotKey {
    private var handler: EventHandlerRef?, reference: EventHotKeyRef?
    private let signature: OSType = 0x43464F56
    var onToggle: (() -> Void)?
    private(set) var status: OSStatus = OSStatus(eventNotHandledErr)
    var statusText: String {
        status == noErr ? "Control+Shift+C 已注册" : "Control+Shift+C 注册失败（\(status)），可从菜单切换悬浮窗"
    }
    func register() {
        unregister()
        var spec = EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _,event,context in
            guard let event,let context else { return OSStatus(eventNotHandledErr) }
            let service = Unmanaged<FloatingToggleHotKey>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID()
            guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&id) == noErr,
                  id.signature == service.signature else { return OSStatus(eventNotHandledErr) }
            service.onToggle?()
            return noErr
        },1,&spec,Unmanaged.passUnretained(self).toOpaque(),&handler)
        status = installed == noErr ? RegisterEventHotKey(8,UInt32(controlKey|shiftKey),
            EventHotKeyID(signature:signature,id:1),GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),&reference) : installed
    }
    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }; reference = nil
        if let handler { RemoveEventHandler(handler) }; handler = nil
    }
}
