import AppKit

// Manual fixture, built as its own process. Never posts events. The system
// text controls own all editing. No file, network, clipboard or text logging.
// xcrun swiftc -parse-as-library mac/Tests/TargetFocusFixture.swift -o .build/mac/TargetFocusFixture
@main
@MainActor
private final class TargetFocusFixture: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var windows = [NSWindow]()
    private var badges = [NSWindow:NSTextField]()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let owner = TargetFocusFixture()
        app.delegate = owner
        withExtendedLifetime(owner) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for (index,screen) in NSScreen.screens.enumerated() {
            makeWindow(screen,index:index)
        }
        guard let first = windows.first else { NSApp.terminate(nil); return }
        first.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func windowDidBecomeKey(_ notification: Notification) { badge(notification,active:true) }
    func windowDidResignKey(_ notification: Notification) { badge(notification,active:false) }

    private func badge(_ notification: Notification, active: Bool) {
        guard let window = notification.object as? NSWindow, let view = badges[window] else { return }
        view.stringValue = active ? "●  当前窗口" : "○  未激活"
        view.textColor = active ? .systemTeal : .secondaryLabelColor
    }

    private func makeWindow(_ screen: NSScreen, index: Int) {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let name = (id.map { CGDisplayIsBuiltin($0) != 0 } ?? false) ? "内建屏" : "外接屏"
        let width = min(560,screen.visibleFrame.width-60)
        let box = CGRect(x:screen.visibleFrame.midX-width/2,y:screen.visibleFrame.midY-245,
                         width:width,height:490)
        let window = NSWindow(contentRect:box,styleMask:[.titled,.closable,.miniaturizable],
                              backing:.buffered,defer:false)
        let heading = "\(name)  ·  窗口 \(index+1)"
        window.title = "触界输入测试  ·  "+heading
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        let body = window.contentView!
        let contentWidth = width-56
        func label(_ text: String, top: CGFloat, size: CGFloat = 13, bold: Bool = false) -> NSTextField {
            let value = NSTextField(labelWithString:text)
            value.font = NSFont.systemFont(ofSize:size,weight:bold ? .semibold : .regular)
            value.frame = CGRect(x:28,y:490-top-28,width:contentWidth,height:28)
            value.textColor = bold ? .labelColor : .secondaryLabelColor
            body.addSubview(value)
            return value
        }
        func field(_ input: NSTextField, _ tip: String, top: CGFloat) {
            input.controlSize = .large
            input.font = .systemFont(ofSize:16)
            input.frame = CGRect(x:28,y:490-top-34,width:contentWidth,height:34)
            input.placeholderString = tip
            body.addSubview(input)
        }
        _ = label(heading,top:22,size:21,bold:true)
        let state = label("○  未激活",top:29)
        state.alignment = .right
        badges[window] = state
        _ = label("验证点按与输入 · 仅使用示例文字，关闭窗口后丢弃",top:58)
        field(NSTextField(),"点这里，输入「北京」",top:95)
        field(NSSearchField(),"搜索框 · 不会提交到网络",top:145)
        _ = label("多行输入 · 试试中文、表情、退格和换行",top:196,bold:true)
        let area = NSTextView.scrollableTextView()
        area.frame = CGRect(x:28,y:490-229-110,width:contentWidth,height:110)
        area.borderType = .bezelBorder
        let editor = area.documentView as! NSTextView
        editor.font = .systemFont(ofSize:16)
        editor.isRichText = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.textContainerInset = NSSize(width:8,height:8)
        body.addSubview(area)
        _ = label("以下两项应保持 Pad 键盘关闭",top:355,bold:true)
        let readonly = NSTextField(string:"只读 · 仅供点按测试")
        readonly.isEditable = false
        field(readonly,"",top:385)
        field(NSSecureTextField(),"安全输入 · 请勿输入任何密码",top:432)
        window.initialFirstResponder = nil
        windows.append(window)
        window.orderFront(nil)
    }
}
