import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Local, opt-in check. No remote session, screen capture, input posting or
// arbitrary AX strings. Only inspect a click inside one of the test apps.
@MainActor
enum EditorCheck {
    private static let apps = ["com.google.Chrome":"chrome", "com.tencent.xinWeChat":"wechat",
                               "com.googlecode.iterm2":"iterm", "com.apple.Safari":"safari"]
    private static let roles = ["AXTextArea","AXTextField","AXGroup","AXWebArea","AXComboBox",
        "AXScrollArea","AXStaticText","AXUnknown","AXWindow","AXSplitGroup","AXLayoutArea","AXButton",
        "AXSearchField","AXSecureTextField","AXUnknownSubrole","AXLink","AXList","AXCell","AXApplication"]

    private static func role(_ node: AXUIElement, _ name: String = kAXRoleAttribute) -> String {
        guard let value = AXTarget.attr(node,name) as? String else { return "-" }
        return roles.contains(value) ? value : "other"
    }

    private static func info(_ node: AXUIElement, window: AXUIElement, point: CGPoint) -> String {
        func flag(_ key: String) -> String {
            guard let b = AXTarget.attr(node,key) as? Bool else { return "-" }
            return b ? "1" : "0"
        }
        let writable = [kAXSelectedTextAttribute,kAXSelectedTextRangeAttribute,kAXValueAttribute]
            .map { AXTarget.writable(node,$0) ? "1" : "0" }.joined()
        let selection = AXTarget.range(AXTarget.attr(node,kAXSelectedTextRangeAttribute)) != nil
        let owned = AXTarget.node(node,kAXWindowAttribute).map { CFEqual($0,window) } ?? false
        let inside = AXTarget.frame(node)?.contains(point) == true
        let flags = [kAXEnabledAttribute,kAXFocusedAttribute,"AXEditable","AXContainsProtectedContent"]
            .map(flag).joined()
        return "\(role(node))/\(role(node,kAXSubroleAttribute)) flags=\(flags) set=\(writable) range=\(selection) owner=\(owned) inside=\(inside)"
    }

    private static func sample(_ system: AXUIElement, point: CGPoint) -> String? {
        guard let active = NSWorkspace.shared.frontmostApplication, let key = apps[active.bundleIdentifier ?? ""]
        else { return nil }
        if IsSecureEventInputEnabled() { return key+" secure" }
        let app = AXUIElementCreateApplication(active.processIdentifier)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&hit) == .success,
              let hit, AXTarget.pid(hit) == active.processIdentifier,
              let window = AXTarget.node(app,kAXFocusedWindowAttribute),
              let box = AXTarget.frame(window), box.contains(point) else { return key+" no-window" }
        let fits = NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayBounds(number.uint32Value).insetBy(dx:-2,dy:-2).contains(box)
        }
        let start = "\(key) fits=\(fits) hit="+info(hit,window:window,point:point)
        guard let field = AXTarget.node(app,kAXFocusedUIElementAttribute) else { return start+" no-focus" }
        return start+" focus="+info(field,window:window,point:point)+" match=\(AXTarget.matches(hit,field))"
    }

    static func run() {
        guard AXIsProcessTrusted() else { print("AX unavailable"); return }
        let confirm = NSAlert()
        confirm.messageText = "触界 · 输入框兼容性检查"
        confirm.informativeText = "开始后 90 秒内，请用 Mac 鼠标依次点按 Chrome 网页输入框、微信聊天框和 iTerm2 普通命令行。仅检查控件类型和权限，不读取文字，不共享屏幕。"
        confirm.addButton(withTitle:"开始检查")
        confirm.addButton(withTitle:"取消")
        NSApp.activate(ignoringOtherApps:true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system,0.08)
        let end = ProcessInfo.processInfo.systemUptime+90
        func clicks() -> UInt32 { CGEventSource.counterForEventType(.hidSystemState,eventType:.leftMouseUp) }
        var previous = clicks(), samples = 0
        print("CHECK ready")
        fflush(stdout)
        while samples < 24 && ProcessInfo.processInfo.systemUptime < end {
            RunLoop.current.run(until:Date(timeIntervalSinceNow:0.06))
            let current = clicks()
            guard current != previous else { continue }
            previous = current
            guard let point = CGEvent(source:nil)?.location else { continue }
            RunLoop.current.run(until:Date(timeIntervalSinceNow:0.14))
            guard clicks() == current, let result = sample(system,point:point) else { continue }
            print("CHECK "+result)
            fflush(stdout)
            samples += 1
        }
    }
}
