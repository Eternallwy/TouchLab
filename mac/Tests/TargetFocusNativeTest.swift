import AppKit

// A real local field editor inside the fixture, scoped to its original
// first responder. The host's asynchronous authorization path stays intact.
private final class LocalField: TargetBackend, TargetEditor, @unchecked Sendable {
    private let field: NSTextField
    let rect: CGRect
    let multiline = false
    @MainActor init(_ field: NSTextField) {
        self.field = field
        rect = field.frame
    }
    func activate(_ bounds: CGRect, permit: () -> Bool) -> Bool { false }
    func editor(at point: CGPoint?, in bounds: CGRect) -> TargetEditor? {
        valid() && (point.map { rect.contains($0) } ?? true) ? self : nil
    }
    @MainActor private var current: Bool {
        guard let editor = field.currentEditor() else { return false }
        return field.window?.firstResponder === editor
    }
    func valid() -> Bool { DispatchQueue.main.sync { current } }
    func apply(_ op: TargetFocus.Edit, permit: () -> Bool) -> Bool {
        guard permit(), case .insert(let text) = op else { return false }
        return DispatchQueue.main.sync {
            guard current, let node = NSAccessibility.unignoredDescendant(of:field)
                    as? NSAccessibilityProtocol else { return false }
            node.setAccessibilitySelectedText(text)
            return true
        }
    }
}

// Exercise AppKit's own accessibility objects inside two hidden windows. No
// AX trust prompt, application activation, event posting or cross-process UI.
// Only the synthetic controls below are read to verify the expected result.
@main @MainActor
struct TargetFocusNativeTest {
    private static func allows(_ obj: NSAccessibilityProtocol) -> Bool {
        TargetEditorRules.route(role:obj.accessibilityRole()?.rawValue ?? "",
            subrole:obj.accessibilitySubrole()?.rawValue,
            enabled:obj.isAccessibilityEnabled(),protected:obj.isAccessibilityProtectedContent(),
            textWritable:obj.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilitySelectedText(_:))),
            rangeWritable:obj.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilitySelectedTextRange(_:)))) != nil
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect:CGRect(x:50,y:50,width:450,height:400),styleMask:[.titled],
                              backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        return window
    }

    private static func verifyInvalidation(_ field: NSTextField, _ other: NSTextField) async {
        let window = field.window!
        precondition(window.makeFirstResponder(field))
        let focus = TargetFocus(backend:LocalField(field))
        focus.allowed = { $0 == 1 }
        focus.select(epoch:1,bounds:window.contentView!.bounds,activate:false)
        var granted: TargetFocus.Grant?
        focus.onGrant = { granted = $0 }
        focus.tap(epoch:1,tapID:1,point:CGPoint(x:field.frame.midX,y:field.frame.midY))
        let limit = DispatchTime.now()+3
        while granted == nil {
            precondition(DispatchTime.now() < limit)
            try? await Task.sleep(nanoseconds:2_000_000)
        }
        let id = granted!.focusID
        let first = await withCheckedContinuation { reply in
            focus.edit(epoch:1,focusID:id,seq:1,op:.insert("北京")) { reply.resume(returning:$0) }
        }
        precondition(first && field.stringValue == "北京")
        precondition(window.makeFirstResponder(nil))
        precondition(other.window!.makeFirstResponder(other))
        let late = await withCheckedContinuation { reply in
            focus.edit(epoch:1,focusID:id,seq:2,op:.insert("迟到")) { reply.resume(returning:$0) }
        }
        precondition(!late && field.stringValue == "北京" && other.stringValue.isEmpty)
        focus.reset()
        print("PASS   隐藏原生窗口切换编辑器后旧焦点失效，两个窗口均未收到迟到提交")
    }

    static func main() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        let a = makeWindow(), b = makeWindow()
        let text = NSTextField(), area = NSTextView(), search = NSSearchField()
        let secure = NSSecureTextField(), label = NSTextField(), readOnly = NSTextView()
        let second = NSTextField()
        label.isEditable = false
        readOnly.isEditable = false
        let inputs: [NSView] = [text,area,search,secure,label,readOnly,second]
        for (index,input) in inputs.enumerated() {
            let win = index < 6 ? a : b
            input.frame = CGRect(x:25,y:50*(index%6)+15,width:360,height:40)
            win.contentView!.addSubview(input)
            precondition(win.makeFirstResponder(input))
            let field = NSAccessibility.unignoredDescendant(of:input) as! NSAccessibilityProtocol
            let denied = (3...5).contains(index)
            precondition(allows(field) != denied, "Unexpected editor capability for fixture \(index)")
            if denied { continue }
            func matches(_ sample: String) -> Bool {
                if input === area { return area.string == sample }
                return (input as! NSTextField).stringValue == sample
            }
            for _ in 0..<50 {
                field.setAccessibilitySelectedText("北京")
                precondition(matches("北京"))
                field.setAccessibilitySelectedText("👩‍💻")
                let cursor = field.accessibilitySelectedTextRange()
                let preceding = field.accessibilityRange(for:cursor.location-1)
                precondition(preceding == NSRange(location:2,length:"👩‍💻".utf16.count))
                field.setAccessibilitySelectedTextRange(preceding)
                field.setAccessibilitySelectedText("")
                precondition(matches("北京"))
                if input === area {
                    field.setAccessibilitySelectedText("\n下一行")
                    precondition(matches("北京\n下一行"))
                }
                field.setAccessibilitySelectedTextRange(NSRange(location:0,length:field.accessibilitySelectedTextRange().location))
                field.setAccessibilitySelectedText("")
                precondition(matches(""))
            }
        }
        precondition(!a.isVisible && !b.isVisible)
        await verifyInvalidation(text,second)
        print("PASS   隐藏原生窗口 2 个，单行、搜索、多行各 50 轮中文和组合字符退格，拒绝密码与单行/多行只读")
    }
}
