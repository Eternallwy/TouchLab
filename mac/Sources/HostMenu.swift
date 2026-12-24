import SwiftUI
import AppKit
import Combine

// The menu bar owns the local stop affordance even while the app has no
// visible window. The border ignores clicks and never takes window focus.
@MainActor
final class HostMenu: NSObject, ObservableObject, NSMenuDelegate, NSWindowDelegate {
    enum Page { case welcome, access, home, settings, help, ended, manage }
    let receiver = LiveReceiver()
    let session = Session()
    @Published var page: Page = CGPreflightScreenCaptureAccess() ? .home : .welcome
    @Published var selected = Set<CGDirectDisplayID>()
    @Published var mayControl = false
    @Published var light: ColorScheme?
    @Published var error = ""
    private weak var window: NSWindow?
    private var icon: NSStatusItem?
    private var stopItem: NSStatusItem?
    private var border: NSPanel?
    private var subscription: AnyCancellable?
    private var sessionSubscription: AnyCancellable?
    private var observers: [NSObjectProtocol] = []
    private var globalKey: Any?
    private var bound = false
    private var lastRequest = false
    private var lastDisplay: CGDirectDisplayID?
    private var previous: LiveReceiver.Stage = .off

    func attach(_ window: NSWindow) {
        guard !bound else { return }
        bound = true
        self.window = window
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.isMovableByWindowBackground = true
        window.collectionBehavior.insert(.moveToActiveSpace)
        let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
        icon = item
        item.button?.image = NSImage(systemSymbolName:"rectangle.on.rectangle",accessibilityDescription:"触界")
        item.button?.imagePosition = .imageLeading
        item.button?.toolTip = "触界"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        subscription = receiver.$stage.removeDuplicates().receive(on:RunLoop.main).sink { [weak self] step in
            self?.stageChanged(step)
        }
        for name in [NSWorkspace.willSleepNotification,NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName:name,object:nil,queue:.main) {
                [weak self] _ in MainActor.assumeIsolated {
                    self?.receiver.mesh?.phase(.hostSleep)
                    self?.stop()
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,
             object:nil,queue:.main) { [weak self] _ in MainActor.assumeIsolated {
                 self?.receiver.mesh?.phase(.hostExit)
                 self?.stop()
             } })
        globalKey = NSEvent.addGlobalMonitorForEvents(matching:.keyDown) { [weak self] event in
            if event.keyCode == 47 && event.modifierFlags.intersection([.command,.control,.option,.shift]) == [.command,.control,.option] {
                Task { @MainActor in self?.stop() }
            }
        }
        if ProcessInfo.processInfo.environment["TOUCHLAB_TRIAL_PARENT"] != nil { show() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if receiver.stage != .connected { stop() }
        else if receiver.product?.asking == true { receiver.product?.setControl(false) }
        sender.orderOut(nil)
        return false
    }

    private func stageChanged(_ stage: LiveReceiver.Stage) {
        guard receiver.stage == stage else { return }
        defer { previous = stage }
        switch stage {
        case .off:
            if previous != .off { page = .ended; show() }
            sessionSubscription = nil
            lastRequest = false
            if let stopItem { NSStatusBar.system.removeStatusItem(stopItem); self.stopItem = nil }
            display(nil)
            icon?.button?.title = ""
        case .joining,.inviting:
            icon?.button?.title = " 配对中"
        case .pending:
            selected = []
            mayControl = false
            icon?.button?.title = " 待确认"
            show()
        case .connected:
            guard let product = receiver.product else { return }
            let stopItem = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
            self.stopItem = stopItem
            stopItem.button?.image = NSImage(systemSymbolName:"stop.fill",accessibilityDescription:"停止")
            stopItem.button?.imagePosition = .imageLeading
            stopItem.button?.title = " 停止"
            stopItem.button?.contentTintColor = .systemRed
            stopItem.button?.target = self
            stopItem.button?.action = #selector(stop)
            page = .home
            window?.orderOut(nil)
            sessionSubscription = product.objectWillChange.receive(on:RunLoop.main).sink { [weak self] in
                self?.syncSession()
            }
            syncSession()
        }
    }

    private func syncSession() {
        guard let remote = receiver.product else { return }
        if remote.asking && !lastRequest {
            page = .home
            show()
        }
        lastRequest = remote.asking
        let name = remote.target.map { $0.builtin ? "内建屏" : "外接屏" } ?? "等待画面"
        icon?.button?.title = " " + name + (session.direct ? "" : " · 仅查看")
        display(remote.controlling ? remote.target?.id : nil)
    }

    private func display(_ id: CGDirectDisplayID?) {
        guard id != lastDisplay else { return }
        lastDisplay = id
        border?.orderOut(nil)
        border = nil
        guard let id, let screen = NSScreen.screens.first(where:{
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }) else { return }
        let frame = NSPanel(contentRect:screen.frame,styleMask:[.borderless,.nonactivatingPanel],
                            backing:.buffered,defer:false)
        frame.setFrame(screen.frame,display:false)
        frame.hidesOnDeactivate = false
        frame.ignoresMouseEvents = true
        frame.setAccessibilityElement(false)
        frame.contentView?.setAccessibilityElement(false)
        frame.isOpaque = false
        frame.hasShadow = false
        frame.backgroundColor = .clear
        frame.level = .statusBar
        frame.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        frame.contentView?.wantsLayer = true
        frame.contentView?.layer?.borderWidth = 2
        frame.contentView?.layer?.borderColor = NSColor(srgbRed:46/255,green:196/255,blue:182/255,alpha:1).cgColor
        frame.orderFrontRegardless()
        border = frame
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title:String,_ image:String,_ action:Selector?,_ key:String = "") {
            let item = NSMenuItem(title:title,action:action,keyEquivalent:key)
            item.target = self
            item.image = NSImage(systemSymbolName:image,accessibilityDescription:nil)
            item.isEnabled = action != nil
            menu.addItem(item)
        }
        add("触界  ·  " + (receiver.product?.message ?? (receiver.stage == .off ? "待连接" : "配对中")),
            "rectangle.on.rectangle",#selector(show))
        menu.addItem(.separator())
        if let product = receiver.product {
            add(session.direct ? "改为仅查看" : "允许控制…",session.direct ? "eye" : "cursorarrow",#selector(changeMode))
            add("管理共享屏幕…  \(product.approved.count) 块","display.2",#selector(manage))
            if session.direct && product.target != nil && NSScreen.screens.count > 1 {
                add(NSScreen.screensHaveSeparateSpaces ? "验证此屏三指切换…" : "三指切换需要独立空间…",
                    "hand.draw",#selector(show))
            }
            add("停止共享","stop.fill",#selector(stop),".")
            menu.items.last?.keyEquivalentModifierMask = [.control,.option,.command]
        } else if receiver.stage == .off {
            add("发起连接…","qrcode",#selector(begin),"n")
            add("权限检查…","lock.shield",#selector(access))
            add("设置…","gearshape",#selector(settings),",")
            add("使用帮助","questionmark.circle",#selector(help))
        } else {
            add("查看连接请求","ipad",#selector(show))
            add("取消连接","xmark.circle",#selector(stop))
        }
        menu.addItem(.separator())
        add("退出触界","power",#selector(quit),"q")
    }

    @objc func show() {
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }
    @objc func stop() {
        guard receiver.stage != .off else { return }
        display(nil)
        receiver.stop()
    }
    @objc func begin() {
        guard receiver.stage == .off else { show(); return }
        error = ""
        if CGPreflightScreenCaptureAccess() {
            page = .home
            receiver.startProduct(session)
            if receiver.stage == .off { error = receiver.note }
        } else { page = .access }
        show()
    }
    @objc func manage() {
        guard let product = receiver.product else { return }
        selected = Set(product.approved.map(\.id))
        page = .manage
        show()
    }
    @objc func changeMode() {
        if session.direct { receiver.product?.setControl(false) }
        else { page = .home; show() }
    }
    @objc func access() { page = .access; show() }
    @objc func settings() { page = .settings; show() }
    @objc func help() { page = .help; show() }
    @objc func quit() { stop(); NSApp.terminate(nil) }
    func hide() { window?.orderOut(nil) }
}

struct HostAccessor: NSViewRepresentable {
    let shell: HostMenu
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { shell.attach(window) } }
        return view
    }
    func updateNSView(_ view: NSView,context: Context) {
        DispatchQueue.main.async { if let window = view.window { shell.attach(window) } }
    }
}
