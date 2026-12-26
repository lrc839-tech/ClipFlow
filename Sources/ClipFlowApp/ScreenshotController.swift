import AppKit
import Carbon
import ClipFlowCore
import ScreenCaptureKit

@MainActor final class ScreenshotController {
    private let preference = "captureShortcut.v1"
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var panel: CapturePanel?
    private var conflict = false
    private var pending = false
    private var stopping = false
    private var previous: NSRunningApplication?
    private(set) var shortcut = CaptureShortcut.standard
    private(set) var status = ""
    var onCopy: (() -> Void)?
    var registered: Bool { registration != nil }

    func start() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,nil,&id) == noErr,
                id.signature == 0x43465343 else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<ScreenshotController>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { owner.capture() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { status = "无法安装截图快捷键"; return }
        shortcut = CaptureShortcut(UserDefaults.standard.string(forKey:preference) ?? "") ?? .standard
        change(shortcut.value, persist: false)
        // Keep the preferred key on disk and retry it on next launch.
        if !registered, shortcut == .standard, conflict {
            let failure = status
            change("2:A", persist: false)
            status = registered
                ? "Option + A 被占用，暂用 Option + Shift + A。释放原键后点「恢复 Option + A」。"
                : failure
        }
    }

    func change(_ raw: String, persist: Bool = true) {
        guard handler != nil else { return }
        guard let choice = CaptureShortcut(raw) else { status = "组合不可用，Control + Shift + C 已用于浮窗"; return }
        if choice != shortcut || registration == nil {
            var fresh: EventHotKeyRef?
            let result = RegisterEventHotKey(choice.key,choice.flags,EventHotKeyID(signature:0x43465343,id:choice.key+1),
                GetApplicationEventTarget(),OptionBits(kEventHotKeyExclusive),&fresh)
            guard result == noErr, let fresh else {
                conflict = result == OSStatus(eventHotKeyExistsErr)
                status = choice.label + " 注册失败，请检查快捷键冲突。" + (registered ? "仍使用 " + shortcut.label : "请更换组合。")
                return
            }
            if let registration { UnregisterEventHotKey(registration) }
            registration = fresh
            shortcut = choice
        }
        if persist { UserDefaults.standard.set(choice.value,forKey:preference) }
        status = shortcut.label + " 已注册"
    }

    func stop() {
        stopping = true
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
        registration = nil
        handler = nil
        finish()
    }

    func capture() {
        guard !stopping, !pending, panel == nil, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { return }
        pending = true
        previous = NSWorkspace.shared.frontmostApplication
        Task { [self] in
            defer { pending = false }
            guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                alert("需要屏幕录制权限", "请在「隐私与安全性」中允许 Mac 复制工具录制屏幕，然后退出并重开。仅在主动截图时采集当前屏幕。", settings:true)
                return
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true)
                guard let display = content.displays.first(where:{$0.displayID == displayID}) else { throw CocoaError(.fileReadUnknown) }
                let config = SCStreamConfiguration()
                let frame = screen.frame
                config.width = Int(frame.width * screen.backingScaleFactor)
                config.height = Int(frame.height * screen.backingScaleFactor)
                config.showsCursor = false
                let filter = SCContentFilter(display:display,excludingWindows:[])
                let image = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
                guard !stopping, screen.frame == frame, NSScreen.screens.contains(screen) else {return}
                let overlay = CapturePanel(contentRect:frame,styleMask:[.borderless],backing:.buffered,defer:false)
                overlay.level = .screenSaver
                overlay.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.stationary]
                overlay.isReleasedWhenClosed = false
                overlay.acceptsMouseMovedEvents = true
                overlay.hidesOnDeactivate = false
                overlay.hasShadow = false
                let view = CaptureView(image:image,screen:screen)
                view.cancel = { [weak self] in self?.finish() }
                view.copy = { [weak self] item in
                    do {
                        _ = try item.write(to:.general)
                        self?.onCopy?()
                        self?.finish()
                    } catch { (self?.panel?.contentView as? CaptureView)?.showHint("复制失败，请缩小选区后重试") }
                }
                panel = overlay
                overlay.contentView = view
                overlay.setFrame(frame,display:true)
                NSApp.activate(ignoringOtherApps:true)
                overlay.makeKeyAndOrderFront(nil)
                overlay.makeFirstResponder(view)
                view.hover(overlay.mouseLocationOutsideOfEventStream)
            } catch {
                alert("无法截图","请检查屏幕录制权限，或在显示器切换完成后重试。",settings:true)
            }
        }
    }

    private func alert(_ title:String,_ detail:String,settings:Bool) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        a.addButton(withTitle:"打开系统设置")
        a.addButton(withTitle:"取消")
        NSApp.activate(ignoringOtherApps:true)
        if a.runModal() == .alertFirstButtonReturn, settings {
            NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    private func finish() {
        guard let panel else { return }
        self.panel = nil
        panel.orderOut(nil)
        panel.contentView = nil
        previous?.activate(options:[])
        previous = nil
    }
}

final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func resignKey() {
        super.resignKey()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isKeyWindow, self.isVisible else { return }
            (self.contentView as? CaptureView)?.cancel()
        }
    }
    override func cancelOperation(_ sender: Any?) { (contentView as? CaptureView)?.cancel() }
}
