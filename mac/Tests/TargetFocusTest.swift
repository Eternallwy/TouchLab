import Foundation
import ApplicationServices
import Carbon.HIToolbox

// No AX permissions, UI, input posting, screen snapshots or field contents.
private final class StubEditor: TargetEditor, TargetBackend, @unchecked Sendable {
    let rect = CGRect(x:-1160,y:-90,width:320,height:40)
    let multiline = true
    private let lock = NSLock()
    private var active = true
    private var missing = 0
    private var operations = [TargetFocus.Edit]()

    var saved: [TargetFocus.Edit] { lock.withLock { operations } }
    func disable() { lock.withLock { active = false } }
    func delayFocus() { lock.withLock { missing = 2 } }
    func activate(_ bounds: CGRect, permit: () -> Bool) -> Bool { permit() }
    func editor(at point: CGPoint?, in bounds: CGRect) -> TargetEditor? {
        let early = lock.withLock {
            guard missing > 0 else { return false }
            missing -= 1
            return true
        }
        return !early && (point.map { rect.contains($0) } ?? true) && valid() ? self : nil
    }
    func valid() -> Bool { lock.withLock { active } }
    func apply(_ op: TargetFocus.Edit, permit: () -> Bool) -> Bool {
        guard permit(), valid() else { return false }
        lock.withLock { operations.append(op) }
        return true
    }
}

@main
struct TargetFocusTest {
    private static func compatibility() {
        typealias Rules = TargetEditorRules
        let keys = [kVK_LeftArrow,kVK_RightArrow,kVK_UpArrow,kVK_DownArrow,kVK_Escape,kVK_Tab,
                    kVK_ANSI_L,kVK_ANSI_A,kVK_ANSI_Z,kVK_ANSI_Z,kVK_ANSI_C,kVK_ANSI_V,kVK_ANSI_X]
        precondition(TargetFocus.Shortcut.allCases.count == keys.count)
        precondition(TargetFocus.Shortcut(rawValue:"return") == nil)
        for (i,action) in TargetFocus.Shortcut.allCases.enumerated() {
            guard let (down,up) = TargetKey.events(.shortcut(action),source:nil) else { fatalError() }
            precondition(down.type == .keyDown && up.type == .keyUp)
            let flags: CGEventFlags = i < 6 ? [] : (action == .redo ? [.maskCommand,.maskShift] : .maskCommand)
            for event in [down,up] {
                precondition(event.flags == flags && event.getIntegerValueField(.keyboardEventKeycode) == Int64(keys[i]))
            }
        }
        func route(_ role: String = kAXTextAreaRole, enabled: Bool? = true,
                   sub: String? = nil, protected: Bool = false, readOnly: Bool = false,
                   text: Bool = false, range: Bool = true, value: Bool = true,
                   selection: Bool = true, focused: Bool = true) -> Rules.Route? {
            Rules.route(role:role,subrole:sub,enabled:enabled,protected:protected,
                        textWritable:text,rangeWritable:range,focused:focused,
                        valueWritable:value,selection:selection,readOnly:readOnly)
        }
        precondition(route() == .application && route(enabled:nil) == .application)
        precondition(route(enabled:false) == nil)
        precondition(route(kAXTextFieldRole,sub:kAXSearchFieldSubrole,text:true) == .selection)
        precondition(route(kAXTextFieldRole,range:false) == .application)
        precondition(route(kAXTextFieldRole,selection:false) == .application)
        precondition(route(kAXTextFieldRole,enabled:false) == nil)
        precondition(route(kAXComboBoxRole,sub:kAXSearchFieldSubrole) == .application)
        precondition(route(text:true,range:false,selection:false) == .multilineSelection)
        precondition(route(kAXStaticTextRole) == nil && route("AXWebArea") == nil)
        for role in [kAXTextFieldRole,kAXTextAreaRole,kAXComboBoxRole] {
            precondition(route(role,sub:kAXSecureTextFieldSubrole,text:true) == nil)
            precondition(route(role,protected:true) == nil && route(role,readOnly:true,text:true) == nil)
            precondition(route(role,range:false,selection:false) == nil && route(role,value:false) == nil)
            precondition(route(role,focused:false) == nil)
            if role != kAXTextFieldRole {
                precondition(route(role,range:false) == nil && route(role,selection:false) == nil)
            }
        }
        precondition(Rules.backspace(cursor:2,previous:nil,rangeWritable:true) == .key)
        precondition(Rules.backspace(cursor:2,previous:CFRange(),rangeWritable:true) == .key)
        let pairRange = CFRange(location:0,length:2)
        precondition(Rules.backspace(cursor:2,previous:pairRange,rangeWritable:true) == .select)
        precondition(Rules.backspace(cursor:2,previous:pairRange,rangeWritable:false) == .key)
        precondition(Rules.backspace(cursor:3,previous:pairRange,rangeWritable:true) == .reject)
        let screen = CGRect(x:-1200,y:0,width:1200,height:800)
        let win = CGRect(x:-1100,y:10,width:950,height:700)
        let click = CGPoint(x:-1030,y:40)
        func visible(_ frame: CGRect?, _ point: CGPoint?, _ owned: Bool, _ exact: Bool) -> CGRect? {
            Rules.visible(frame:frame,window:win,bounds:screen,point:point,ownedFocus:owned,exactHit:exact)
        }
        precondition(visible(nil,click,true,true)?.contains(click) == true)
        precondition(visible(nil,click,true,false) == nil && visible(nil,click,false,true) == nil)
        precondition(visible(nil,nil,true,false)?.midX == win.midX)
        precondition(visible(nil,nil,false,false) == nil)
        precondition(visible(nil,.zero,true,true) == nil)
        let offscreen = CGRect(x:120,y:30,width:300,height:40)
        precondition(visible(offscreen,nil,true,true) == nil)
        precondition(visible(win,click,false,false) == win)
        print("PASS   缺少控件位置时校验窗口归属与精确命中，拒绝屏外坐标")
        func allows(_ sub: String? = nil, protected: Bool = false, readOnly: Bool = false,
                    editable: Bool? = nil, enabled: Bool? = nil, area: Bool = false) -> Bool {
            Rules.permitsKeyboard(subrole:sub,protected:protected,readOnly:readOnly,
                                 editable:editable,enabled:enabled,writableArea:area)
        }
        precondition(allows() && allows(kAXSearchFieldSubrole))
        precondition(!allows(kAXSecureTextFieldSubrole) && !allows(protected:true))
        precondition(!allows(readOnly:true) && !allows(editable:false))
        precondition(!allows(enabled:false) && allows(enabled:false,area:true))
        precondition(Rules.keyboardAnchor(window:win,field:nil).midX == win.midX)
        precondition(Rules.keyboardAnchor(window:win,field:offscreen).midX == win.midX)
        print("PASS   手动键盘无需控件几何或选区，独立拒绝安全、只读和禁用控件")
        let pair = TargetKey.events(.insert("中文👩‍💻e\u{301}"),source:nil)!
        precondition(pair.0.type == .keyDown && pair.1.type == .keyUp && pair.0.flags.isEmpty)
        precondition(TargetKey.events(.backspace,source:nil)?.0.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Delete))
        precondition(TargetKey.events(.newline,source:nil) == nil && TargetKey.events(.insert("text\n"),source:nil) == nil)
        print("PASS   网页和自绘焦点、定向文字事件预演、单行限制、密码及只读拒绝")
    }

    @MainActor
    static func wait(_ ready: () -> Bool) async {
        let deadline = DispatchTime.now() + 3
        while !ready() {
            precondition(DispatchTime.now() < deadline,"focus worker timed out")
            try? await Task.sleep(nanoseconds:2_000_000)
        }
    }

    @MainActor
    static func main() async {
        compatibility()
        let box = CGRect(x:-1600,y:-180,width:1600,height:1000)
        let click = CGPoint(x:-1000,y:-70)
        let backend = StubEditor()
        let host = TargetFocus(backend:backend)
        var valid = true
        var grant: TargetFocus.Grant?
        var activations = 0, revokes = 0
        host.allowed = { valid && $0 == 1 }
        host.onActivation = { epoch,success in
            precondition(success && epoch == 1)
            activations += 1
        }
        host.onGrant = { grant = $0 }
        host.onRevoke = { _,_,_ in grant = nil; revokes += 1 }
        host.select(epoch:1,bounds:box,activate:true)
        await wait { activations == 1 }
        precondition(grant == nil)
        host.tap(epoch:2,tapID:1,point:click)
        host.tap(epoch:1,tapID:2,point:.zero)
        precondition(revokes == 1 && grant == nil)
        host.tap(epoch:1,tapID:3,point:click)
        host.tap(epoch:1,tapID:4,point:click)
        await wait { grant != nil }
        let g = grant!
        precondition(g.epoch == 1 && g.origin == .tap(4) && g.multiline && revokes == 2)
        precondition(g.rect == CGRect(x:0.275,y:0.09,width:0.2,height:0.04))
        precondition(TargetFocus.normalized(box.offsetBy(dx:1610,dy:0),in:box) == nil)
        precondition(TargetFocus.normalized(box.offsetBy(dx:-800,dy:-500),in:box)
                     == CGRect(x:0,y:0,width:0.5,height:0.5))

        var ok = 0, refused = 0
        func submit(_ seq: UInt32, _ op: TargetFocus.Edit, _ epoch: UInt32 = 1, id: UInt32? = nil) {
            host.edit(epoch:epoch,focusID:id ?? g.focusID,seq:seq,op:op) {
                if $0 { ok += 1 } else { refused += 1 }
            }
        }
        let value = TargetFocus.Edit.insert("北京👩‍💻e\u{301}")
        submit(1,value,99)
        submit(1,value,id:g.focusID+1)
        submit(1,value)
        submit(1,value)
        submit(2,.backspace)
        submit(3,.newline)
        await wait { ok == 4 }
        submit(1,value)
        precondition(ok == 5 && refused == 2 && backend.saved == [value,.backspace,.newline])
        submit(5,value)
        precondition(refused == 3 && revokes == 3 && grant == nil)
        print("PASS   仅新点按获准、负坐标映射、中文与组合字符、重复提交、错代和乱序阻断")

        host.tap(epoch:1,tapID:5,point:click)
        await wait { grant != nil }
        submit(1,value,id:grant!.focusID)
        host.select(epoch:2,bounds:box,activate:false)
        await wait { refused == 4 }
        host.select(epoch:1,bounds:box,activate:false)
        host.tap(epoch:1,tapID:6,point:click)
        await wait { grant != nil }
        valid = false
        submit(1,value,id:grant!.focusID)
        precondition(refused == 5 && grant == nil)
        valid = true
        host.tap(epoch:1,tapID:7,point:click)
        await wait { grant != nil }
        backend.disable()
        await wait { grant == nil }
        host.tap(epoch:1,tapID:8,point:click)
        await wait { revokes == 7 }
        precondition(grant == nil && backend.saved.count == 3)
        host.reset()
        print("PASS   换屏撤销在途编辑、控制到期、控件失焦、拒绝无法验证的输入框")

        let editor = StubEditor()
        editor.delayFocus()
        let held = TargetFocus(backend:editor)
        held.allowed = { $0 == 1 }
        held.onGrant = { grant = $0 }
        held.onRevoke = { _,_,_ in grant = nil }
        held.select(epoch:1,bounds:box,activate:false)
        held.tap(epoch:1,tapID:1,point:click)
        await wait { grant != nil }
        let oldFocus = grant!.focusID
        var results = [Bool]()
        held.edit(epoch:1,focusID:oldFocus,seq:1,op:value) { results.append($0) }
        held.revoke()
        precondition(grant == nil && results == [false])
        held.tap(epoch:1,tapID:2,point:click)
        await wait { grant != nil }
        precondition(grant!.focusID != oldFocus && editor.saved.isEmpty)
        held.edit(epoch:1,focusID:oldFocus,seq:1,op:value) { results.append($0) }
        held.edit(epoch:1,focusID:grant!.focusID,seq:1,op:.backspace) { results.append($0) }
        await wait { results.count == 3 }
        precondition(results == [false,false,true] && editor.saved == [.backspace])
        held.reset()
        print("PASS   同屏停控撤销在途编辑，恢复后仅新点按允许输入")

        // No tap in this generation. A pending cancel or a late tap blur must
        // never authorize or cancel the other request with the same number.
        held.select(epoch:1,bounds:box,activate:false)
        held.keyboard(epoch:1,seq:1)
        held.cancel(epoch:1,origin:.keyboard(1),focusID:0)
        held.keyboard(epoch:1,seq:2)
        await wait { grant != nil }
        let manual = grant!.focusID
        precondition(grant?.origin == .keyboard(2))
        held.cancel(epoch:1,origin:.tap(2),focusID:0)
        held.cancel(epoch:2,origin:.keyboard(2),focusID:manual)
        held.cancel(epoch:1,origin:.keyboard(2),focusID:oldFocus)
        held.cancel(epoch:1,origin:.keyboard(1),focusID:0)
        precondition(grant?.focusID == manual)
        held.edit(epoch:1,focusID:manual,seq:1,op:value) { results.append($0) }
        await wait { results.count == 4 }
        precondition(results.last == true && editor.saved == [.backspace,value])
        held.cancel(epoch:1,origin:.keyboard(2),focusID:manual)
        precondition(grant == nil)
        held.keyboard(epoch:1,seq:3)
        held.tap(epoch:1,tapID:3,point:click)
        held.cancel(epoch:1,origin:.keyboard(3),focusID:0)
        await wait { grant != nil }
        precondition(grant?.origin == .tap(3))
        held.reset()
        print("PASS   手动复核焦点、撤销、同号点按与迟到回执隔离")

        held.select(epoch:1,bounds:box,activate:false)
        held.keyboard(epoch:1,seq:4)
        await wait { grant != nil }
        let paused = grant!.focusID
        held.hold()
        precondition(grant == nil)
        held.edit(epoch:1,focusID:paused,seq:1,op:.shortcut(.copy)) { precondition(!$0) }
        held.keyboard(epoch:1,seq:5,resumeFocus:paused)
        await wait { grant?.origin == .keyboard(5) }
        let renewed = grant!.focusID
        precondition(renewed != paused)
        held.edit(epoch:1,focusID:renewed,seq:1,op:.shortcut(.left)) { results.append($0) }
        await wait { results.count == 5 }
        precondition(results.last == true && editor.saved.last == .shortcut(.left))
        // Pad-only pause can precede the host's deadline.
        held.keyboard(epoch:1,seq:6,resumeFocus:renewed)
        await wait { grant?.origin == .keyboard(6) }
        let inflight = grant!.focusID
        held.edit(epoch:1,focusID:inflight,seq:1,op:value) { results.append($0) }
        held.hold()
        held.keyboard(epoch:1,seq:7,resumeFocus:inflight)
        precondition(grant == nil && results.count == 6 && results.last == false)
        held.keyboard(epoch:1,seq:8)
        await wait { grant?.origin == .keyboard(8) }
        let dismissed = grant!.focusID
        held.hold()
        held.cancel(epoch:1,origin:.keyboard(8),focusID:dismissed)
        held.keyboard(epoch:1,seq:9,resumeFocus:dismissed)
        precondition(grant == nil)
        held.keyboard(epoch:1,seq:10)
        await wait { grant?.origin == .keyboard(10) }
        let expired = grant!.focusID
        held.hold()
        try? await Task.sleep(nanoseconds:1_450_000_000)
        held.keyboard(epoch:1,seq:11,resumeFocus:expired)
        precondition(grant == nil)
        held.keyboard(epoch:1,seq:12)
        await wait { grant?.origin == .keyboard(12) }
        let changed = grant!.focusID
        held.hold()
        editor.disable()
        var denied = false
        held.onRevoke = { _,origin,_ in denied = origin == .keyboard(13) }
        held.keyboard(epoch:1,seq:13,resumeFocus:changed)
        await wait { denied }
        precondition(grant == nil && editor.saved == [.backspace,value,.shortcut(.left)])
        print("PASS   快捷键白名单、暂停后同控件新授权、在途编辑、撤回、超时及失焦均不续接")

        precondition(!TargetFocus.Edit.newline.valid(multiline:false))
        for item in ["", "\n", "\r", "\t", "\0", "\u{2028}", String(repeating:"a",count:4097)] {
            precondition(!TargetFocus.Edit.insert(item).valid(multiline:false))
        }
        precondition(TargetFocus.Edit.insert(String(repeating:"🙂",count:1024)).valid(multiline:false))
        print("PASS   禁止单行提交和控制字符、4096 字节边界")
    }
}
