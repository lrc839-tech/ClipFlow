import AppKit
import Carbon
import ClipFlowCore

private struct FloatingPalette {
    let background: NSColor
    let text: NSColor
    let accent: NSColor
    let appearance: NSAppearance.Name

    init(_ theme: ClipTheme) {
        func rgb(_ value: Int) -> NSColor {
            NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                    green: CGFloat((value >> 8) & 255) / 255,
                    blue: CGFloat(value & 255) / 255, alpha: 1)
        }
        appearance = theme == .dark ? .darkAqua : .aqua
        switch theme {
        case .light: (background, text, accent) = (rgb(0xFFFFFF), rgb(0x12151B), rgb(0x004FAF))
        case .dark:  (background, text, accent) = (rgb(0x161719), rgb(0xF5F6F9), rgb(0xB2D5FF))
        case .gold:  (background, text, accent) = (rgb(0xFAF6EE), rgb(0x2B241E), rgb(0x69471F))
        }
    }
}

@MainActor final class FloatingHistoryPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var palette = FloatingPalette(.gold)
    private let tint = NSView()
    private var previewPanel: NSPanel?
    private var previewID: UUID?
    private var previewTask: Task<Void, Never>?
    private var imageRecordIDs: Set<UUID> = []
    var loadImagePreview: ((UUID) async -> NSImage?)?
    private var stack: NSStackView?
    private var buttons: [NSButton] = []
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

    func applyTheme(_ theme: ClipTheme) {
        palette = FloatingPalette(theme)
        updateAppearance()
    }

    private func updateAppearance() {
        guard let panel else { return }
        panel.appearance = NSAppearance(named: palette.appearance)
        tint.layer?.backgroundColor = palette.background.withAlphaComponent(0.82).cgColor
        for row in buttons.indices { styleButton(row) }
    }

    private func styleButton(_ row: Int) {
        let button = buttons[row]
        let focused = row == hovered && button.isEnabled
        button.contentTintColor = focused ? palette.accent : palette.text
        button.layer?.backgroundColor = focused ? palette.accent.withAlphaComponent(0.12).cgColor : nil
        button.layer?.borderColor = palette.accent.withAlphaComponent(0.4).cgColor
        button.layer?.borderWidth = focused ? 1 : 0
    }

    func hide() {
        hoverTimer?.invalidate(); hoverTimer=nil
        clearImagePreview()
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
        material.material = .underWindowBackground
        material.blendingMode = .behindWindow
        material.state = .active
        panel.contentView = material
        // Tint only the material behind the rows, never the copied images.
        tint.wantsLayer = true
        tint.frame = material.bounds
        tint.autoresizingMask = [.width, .height]
        material.addSubview(tint)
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
            let button = NSButton(title:"",target:self,action:#selector(select(_:)))
            button.tag = index+1
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.alignment = .left
            button.cell?.lineBreakMode = .byTruncatingTail
            button.cell?.usesSingleLineMode = true
            button.imagePosition = .imageLeft
            button.imageScaling = .scaleProportionallyDown
            button.setContentHuggingPriority(.defaultLow,for:.horizontal)
            button.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            stack.addArrangedSubview(button)
            let height = button.heightAnchor.constraint(equalToConstant:16)
            NSLayoutConstraint.activate([button.widthAnchor.constraint(equalTo:stack.widthAnchor),height])
            heights.append(height)
            buttons.append(button)
        }
        self.panel = panel
        self.stack = stack
        refreshButtons()
        updateAppearance()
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
        imageRecordIDs = Set(records.compactMap { record in
            guard let record, thumbnails[record.id] != nil || record.snapshot.contentKind == "image" else { return nil }
            return record.id
        })
        refreshButtons()
        setHovered(hovered,animated:false)
        if isVisible { resolveMousePosition() }
    }

    private func refreshButtons() {
        for index in buttons.indices {
            buttons[index].title = titles[index]
            buttons[index].toolTip = titles[index]+" · 点击粘贴到当前应用"
            buttons[index].isEnabled = ids[index] != nil
            buttons[index].image = images[index]
        }
    }

    private func resolveMousePosition() {
        guard let panel, let stack else { return }
        let point = stack.convert(panel.convertPoint(fromScreen:NSEvent.mouseLocation), from:nil)
        // Use the unexpanded row positions so an animated row cannot move
        // the hover boundary back and forth under a stationary pointer.
        let index: Int?
        if stack.bounds.contains(point) {
            let offset = stack.isFlipped ? point.y - stack.bounds.minY : stack.bounds.maxY - point.y
            index = min(buttons.count - 1, Int(offset / (stack.bounds.height / CGFloat(buttons.count))))
        } else {
            index = nil
        }
        if index != hovered { setHovered(index) }
        updateImagePreview(for: index.flatMap { ids[$0] }.flatMap { imageRecordIDs.contains($0) ? $0 : nil })
    }

    func windowWillClose(_ notification: Notification) {
        hoverTimer?.invalidate(); hoverTimer=nil
        clearImagePreview()
    }

    private func clearImagePreview() {
        previewTask?.cancel()
        previewTask = nil
        previewID = nil
        previewPanel?.orderOut(nil)
        (previewPanel?.contentView as? NSImageView)?.image = nil
    }

    private func updateImagePreview(for id: UUID?) {
        guard id != previewID else { return }
        clearImagePreview()
        guard let id, let loadImagePreview else { return }
        previewID = id
        previewTask = Task { [weak self] in
            guard let image = await loadImagePreview(id), !Task.isCancelled,
                  let self, self.isVisible, self.previewID == id else { return }
            self.showImagePreview(image)
        }
    }

    private func showImagePreview(_ image: NSImage) {
        guard let panel, let screen = panel.screen, image.size.width > 0, image.size.height > 0 else { return }
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let gap: CGFloat = 10
        let right = visible.maxX - panel.frame.maxX - gap
        let left = panel.frame.minX - visible.minX - gap
        let useRight = right >= 360 || right >= left
        let sideWidth = useRight ? right : left
        guard sideWidth > 0 else { return }
        let scale = min(sideWidth / image.size.width, visible.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let x = useRight ? panel.frame.maxX + gap : panel.frame.minX - gap - size.width
        let y = min(max(panel.frame.midY - size.height / 2, visible.minY), visible.maxY - size.height)
        let preview = previewPanel ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                               backing: .buffered, defer: false)
        preview.level = .floating
        preview.ignoresMouseEvents = true
        preview.hidesOnDeactivate = false
        preview.collectionBehavior = panel.collectionBehavior
        let view = (preview.contentView as? NSImageView) ?? NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.image = image
        preview.contentView = view
        preview.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        previewPanel = preview
        preview.orderFrontRegardless()
    }

    private func setHovered(_ index: Int?, animated: Bool = true) {
        guard let panel, let stack else { return }
        hovered = index
        // Content coordinates include the transparent title bar. Spacing is 11pt.
        let available = max(0,(panel.contentView?.bounds.height ?? 240)-26-8-11)
        let sizes = FloatingPanelLayout.rowHeights(available:available,hovered:index)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.12 : 0
            context.allowsImplicitAnimation = animated
            for row in buttons.indices {
                heights[row].constant = sizes[row]
                let distance = index.map { abs(row-$0) }
                let focused = distance == 0
                styleButton(row)
                buttons[row].font = .systemFont(ofSize:focused ? 14 : 11,
                    weight:focused ? .medium : .regular)
                let imageSize: CGFloat = focused ? max(1,min(26,sizes[row]-6)) : 14
                let ratio = imageRatios[row]
                let height = min(imageSize,imageSize*1.5/max(ratio,0.01))
                images[row]?.size = NSSize(width:height*ratio,height:height)
                buttons[row].needsDisplay = true
            }
            stack.superview?.layoutSubtreeIfNeeded()
        }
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
