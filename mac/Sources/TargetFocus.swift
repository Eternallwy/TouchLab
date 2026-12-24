import AppKit
import ApplicationServices
import Carbon.HIToolbox

// The input receiver owns authorization. The AX queue never decides whether
// the lease is fresh, and the main thread never waits for a target application.
protocol TargetEditor: AnyObject, Sendable {
    var rect: CGRect { get }
    var multiline: Bool { get }
    func valid() -> Bool
    func apply(_ op: TargetFocus.Edit, permit: () -> Bool) -> Bool
}

protocol TargetBackend: AnyObject, Sendable {
    func activate(_ bounds: CGRect, permit: () -> Bool) -> Bool
    func editor(at point: CGPoint?, in bounds: CGRect) -> TargetEditor?
}

// AppKit's NSTextView can report AXEnabled=false in both writable and
// read-only modes. Only the former has a writable AXSelectedText. Check the
// focused element's actual editing capabilities, not just AXEnabled.
enum TargetEditorRules {
    enum Route: Equatable {
        case selection, multilineSelection, application
    }

    // An explicit keyboard request authorizes typing into the active window.
    // Accessibility metadata vetoes unsafe targets. It is not the keyboard.
    static func permitsKeyboard(subrole: String?, protected: Bool, readOnly: Bool,
                                editable: Bool?, enabled: Bool?, writableArea: Bool) -> Bool {
        guard subrole != kAXSecureTextFieldSubrole, !protected, !readOnly,
              editable != false else { return false }
        return enabled != false || writableArea
    }

    static func keyboardAnchor(window: CGRect, field: CGRect?) -> CGRect {
        if let field {
            let clipped = window.intersection(field)
            if !clipped.isEmpty && clipped.height <= 100 { return clipped }
        }
        return CGRect(x:window.midX-16,y:window.midY-16,width:32,height:32).intersection(window)
    }

    enum Backspace { case select, key, reject }

    // Some accessibility bridges report a zero-length range for every index.
    // Only use a key before attempting a selection change, never as a retry.
    static func backspace(cursor: Int, previous: CFRange?, rangeWritable: Bool) -> Backspace {
        guard cursor > 0 else { return .reject }
        guard let previous, previous.length != 0 else { return .key }
        guard previous.length > 0, previous.length <= cursor,
              previous.location == cursor - previous.length else { return .reject }
        return rangeWritable ? .select : .key
    }

    // Position the IME without making a missing accessibility frame proof
    // of focus. A missing rectangle needs independently verified ownership.
    static func visible(frame: CGRect?, window: CGRect, bounds: CGRect, point: CGPoint?,
                        ownedFocus: Bool, exactHit: Bool) -> CGRect? {
        let box = window.intersection(bounds)
        guard !box.isEmpty else { return nil }
        if let point, !box.contains(point) { return nil }
        if let frame {
            let shown = frame.intersection(box)
            guard !shown.isEmpty, point.map({ shown.contains($0) }) ?? true else { return nil }
            return shown
        }
        guard ownedFocus, point == nil || exactHit else { return nil }
        let anchor = point ?? CGPoint(x:box.midX,y:box.midY)
        return CGRect(x:anchor.x-16,y:anchor.y-16,width:32,height:32).intersection(box)
    }

    static func route(role: String, subrole: String?, enabled: Bool?, protected: Bool,
                      textWritable: Bool, rangeWritable: Bool,
                      focused: Bool = false, valueWritable: Bool = false,
                      selection: Bool = false, readOnly: Bool = false) -> Route? {
        guard !protected, !readOnly else { return nil }
        if let subrole, subrole != kAXUnknownSubrole {
            guard (role == kAXTextFieldRole || role == kAXComboBoxRole), subrole == kAXSearchFieldSubrole else { return nil }
        }
        let area = role == kAXTextAreaRole
        guard area || role == kAXTextFieldRole || role == kAXComboBoxRole else { return nil }
        if textWritable {
            guard area || enabled == true else { return nil }
            return area ? .multilineSelection : .selection
        }
        // A selectable label or terminal transcript alone is not sufficient.
        // Do not replace AXValue: it could overwrite the entire document.
        guard focused, enabled != false, valueWritable else { return nil }
        // A focused text field with a writable value and visible caret can
        // receive keys without exposing a setter for its selection range.
        // Combo boxes and text areas can also be non-editable selectors.
        if role == kAXTextFieldRole, enabled == true, selection || rangeWritable { return .application }
        guard rangeWritable, selection else { return nil }
        return .application
    }
}

@MainActor
final class TargetFocus {
    enum Miss { case window, focus, process, geometry, hit, capability, validation, elapsed }
    enum Origin: Equatable {
        case tap(UInt32), keyboard(UInt32)
    }
    struct Grant {
        let epoch, focusID: UInt32
        let origin: Origin
        let rect: CGRect
        let multiline: Bool
        let resumed: Bool
    }
    enum Shortcut: String, CaseIterable {
        case left, right, up, down, escape, tab, location, selectAll, undo, redo, copy, paste, cut

        var binding: (Int, CGEventFlags) {
            switch self {
            case .left: return (kVK_LeftArrow, [])
            case .right: return (kVK_RightArrow, [])
            case .up: return (kVK_UpArrow, [])
            case .down: return (kVK_DownArrow, [])
            case .escape: return (kVK_Escape, [])
            case .tab: return (kVK_Tab, [])
            case .location: return (kVK_ANSI_L, .maskCommand)
            case .selectAll: return (kVK_ANSI_A, .maskCommand)
            case .undo: return (kVK_ANSI_Z, .maskCommand)
            case .redo: return (kVK_ANSI_Z, [.maskCommand, .maskShift])
            case .copy: return (kVK_ANSI_C, .maskCommand)
            case .paste: return (kVK_ANSI_V, .maskCommand)
            case .cut: return (kVK_ANSI_X, .maskCommand)
            }
        }

        var movesFocus: Bool { self == .tab || self == .location || self == .escape }
    }
    enum Edit: Equatable {
        case insert(String), backspace, newline, shortcut(Shortcut)

        func valid(multiline: Bool) -> Bool {
            switch self {
            case .insert(let value):
                guard !value.isEmpty, value.utf8.count <= 4096 else { return false }
                return value.unicodeScalars.allSatisfy {
                    if CharacterSet.newlines.contains($0) { return multiline && $0 == "\n" }
                    return $0.properties.generalCategory != .control
                }
            case .newline: return multiline
            case .backspace, .shortcut: return true
            }
        }
    }
    private struct Pending {
        let seq: UInt32
        let operation: Edit
        let deadline: TimeInterval
        var replies: [(Bool) -> Void]
    }

    var allowed: (UInt32) -> Bool = { _ in false }
    var onGrant: ((Grant) -> Void)?
    var onMiss: ((Miss) -> Void)?
    var onRevoke: ((UInt32,Origin,UInt32) -> Void)?
    var onActivation: ((UInt32,Bool) -> Void)?
    private let queue = DispatchQueue(label:"dev.leo.touchlab.target-ax",qos:.userInitiated)
    private let backend: TargetBackend
    private var epoch: UInt32 = 0
    private var bounds = CGRect.null
    private var revision: UInt64 = 0
    private var origin: Origin?
    private var serial: UInt32 = 0
    private var editor: TargetEditor?
    private var grant: Grant?
    // This reference cannot post input. Only a fresh, one-shot request may
    // validate that exact receiver. Never ask the backend for a replacement.
    private struct Suspended {
        let grant: Grant
        let editor: TargetEditor
        let deadline: TimeInterval
    }
    private var suspended: Suspended?
    var onLeaseCheck: (() -> Void)?
    private var committed: UInt32 = 0
    private var pending = [Pending]()
    private var expires: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(backend: TargetBackend? = nil) { self.backend = backend ?? AXTargetBackend() }

    func reset() {
        revoke()
        epoch = 0
        bounds = .null
    }

    func cancel(epoch: UInt32, origin: Origin, focusID: UInt32) {
        if let old = suspended?.grant, old.epoch == epoch, old.origin == origin,
           focusID == 0 || old.focusID == focusID {
            suspended = nil
            return
        }
        // A client may have cancelled before the grant reached it.
        guard epoch == self.epoch, origin == self.origin,
              focusID == 0 || focusID == grant?.focusID else { return }
        revoke()
    }

    private func checkpoint() -> Suspended? {
        guard let grant, case .keyboard = grant.origin, let editor,
              pending.isEmpty, now < expires else { return nil }
        return Suspended(grant:grant,editor:editor,deadline:min(now+1.4,expires))
    }

    func hold() {
        let old = checkpoint()
        revoke()
        guard let old else { return }
        suspended = old
        let r = revision
        DispatchQueue.main.asyncAfter(deadline:.now()+1.4) { [weak self] in
            if self?.revision == r { self?.suspended = nil }
        }
    }

    func revoke() {
        suspended = nil
        revision &+= 1
        let previous = origin
        let id = grant?.focusID ?? 0
        let waiting = pending
        pending.removeAll()
        origin = nil
        committed = 0
        editor = nil
        grant = nil
        expires = 0
        if let previous { onRevoke?(epoch,previous,id) }
        for p in waiting { for reply in p.replies { reply(false) } }
    }

    // Only called from the dedicated AX queue, immediately before a mutation.
    private func permit(until deadline: TimeInterval) -> () -> Bool {
        let r = revision
        return { [weak self] in
            DispatchQueue.main.sync {
                guard let self else { return false }
                return self.revision == r && self.now < deadline && self.allowed(self.epoch)
            }
        }
    }

    func select(epoch: UInt32, bounds: CGRect, activate: Bool) {
        reset()
        guard epoch > 0, epoch <= UInt32(Int32.max), bounds.width > 1, bounds.height > 1,
              !bounds.isInfinite, !bounds.isNull else { return }
        self.epoch = epoch
        self.bounds = bounds
        guard activate, allowed(epoch) else { return }
        let r = revision, check = permit(until:now+0.45)
        queue.async { [weak self,backend] in
            let raised = check() && backend.activate(bounds,permit:check)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == r, self.allowed(epoch) else { return }
                self.onActivation?(epoch,raised)
            }
        }
    }

    func tap(epoch: UInt32, tapID: UInt32, point: CGPoint) {
        guard tapID > 0, tapID <= UInt32(Int32.max) else { return }
        resolve(epoch:epoch,origin:.tap(tapID),point:point)
    }

    func keyboard(epoch: UInt32, seq: UInt32, resumeFocus: UInt32? = nil) {
        guard seq > 0, seq <= UInt32(Int32.max), epoch == self.epoch else { return }
        guard let resumeFocus else {
            resolve(epoch:epoch,origin:.keyboard(seq),point:nil)
            return
        }
        // The Pad can hit its shorter deadline while the Mac is still live.
        guard let old = suspended ?? checkpoint(), old.grant.focusID == resumeFocus,
              old.grant.epoch == epoch, case .keyboard(let previous) = old.grant.origin,
              previous < seq, now < old.deadline else {
            onRevoke?(epoch,.keyboard(seq),0)
            return
        }
        resolve(epoch:epoch,origin:.keyboard(seq),point:nil,resuming:old)
    }

    private func resolve(epoch: UInt32, origin: Origin, point: CGPoint?, resuming: Suspended? = nil) {
        guard epoch > 0, epoch == self.epoch else { return }
        revoke()
        guard allowed(epoch), point.map({ bounds.contains($0) }) ?? true, serial < UInt32(Int32.max) else {
            onRevoke?(epoch,origin,0)
            return
        }
        self.origin = origin
        let deadline = min(now+0.55,resuming?.deadline ?? .infinity)
        let r = revision, check = permit(until:deadline)
        let activity = backend is AXTargetBackend ? AXTargetEditor.localActivity : nil
        // The click is already posted. Let the destination make its field the
        // first responder. Web content can publish its AX focus a few turns later.
        queue.asyncAfter(deadline:.now()+0.028) { [weak self,backend,bounds] in
            var candidate: TargetEditor?
            for delay in [0.0,0.045,0.095] {
                if delay > 0 { Thread.sleep(forTimeInterval:delay) }
                guard check(), activity == nil || activity == AXTargetEditor.localActivity else { break }
                if let resuming {
                    if resuming.editor.valid() { candidate = resuming.editor }
                    break
                }
                candidate = backend.editor(at:point,in:bounds)
                if candidate != nil { break }
            }
            let accepted = check() && (activity == nil || activity == AXTargetEditor.localActivity) ? candidate : nil
            let miss: Miss = candidate != nil ? .elapsed :
                (resuming == nil ? (backend as? AXTargetBackend)?.miss ?? .validation : .validation)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == r else { return }
                guard let accepted, self.now < deadline, self.allowed(epoch),
                      let rect = Self.normalized(accepted.rect,in:bounds) else {
                    self.onMiss?(miss)
                    self.revoke()
                    return
                }
                self.serial += 1
                let grant = Grant(epoch:epoch,focusID:self.serial,origin:origin,
                                  rect:rect,multiline:accepted.multiline,resumed:resuming != nil)
                self.editor = accepted
                self.grant = grant
                self.expires = self.now+30
                self.monitor(r)
                self.onGrant?(grant)
            }
        }
    }

    static func normalized(_ rect: CGRect, in bounds: CGRect) -> CGRect? {
        let visible = rect.intersection(bounds)
        guard bounds.width > 1, bounds.height > 1, !visible.isEmpty,
              !rect.isInfinite, !bounds.isInfinite else { return nil }
        return CGRect(x:(visible.minX-bounds.minX)/bounds.width,
                      y:(visible.minY-bounds.minY)/bounds.height,
                      width:visible.width/bounds.width,height:visible.height/bounds.height)
    }

    private func monitor(_ r: UInt64) {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.18) { [weak self] in
            guard let self, self.revision == r, let editor = self.editor else { return }
            if !self.allowed(self.epoch) {
                self.onLeaseCheck?()
                if self.revision == r { self.revoke() }
                return
            }
            guard self.now < self.expires else { self.revoke(); return }
            self.queue.async { [weak self] in
                let valid = editor.valid()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.revision == r else { return }
                    if valid { self.monitor(r) } else { self.revoke() }
                }
            }
        }
    }

    func edit(epoch: UInt32, focusID: UInt32, seq: UInt32, op: Edit, reply: @escaping (Bool) -> Void) {
        guard let grant, grant.epoch == epoch, grant.focusID == focusID else { reply(false); return }
        guard allowed(epoch), now < expires, seq > 0, seq <= UInt32(Int32.max) else {
            revoke()
            reply(false)
            return
        }
        if case .shortcut = op, case .tap = grant.origin { reply(false); return }
        if seq <= committed { reply(true); return }
        if let i = pending.firstIndex(where:{ $0.seq == seq }) {
            guard pending[i].operation == op, pending[i].replies.count < 4 else {
                revoke()
                reply(false)
                return
            }
            pending[i].replies.append(reply)
            return
        }
        guard op.valid(multiline:grant.multiline), pending.count < 12,
              seq == (pending.last?.seq ?? committed) + 1 else {
            revoke()
            reply(false)
            return
        }
        pending.append(Pending(seq:seq,operation:op,deadline:now+0.45,replies:[reply]))
        if pending.count == 1 { submit() }
    }

    private func submit() {
        guard let first = pending.first, let editor else { return }
        let r = revision, check = permit(until:min(first.deadline,expires))
        queue.async { [weak self] in
            let done = check() && editor.apply(first.operation,permit:check)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == r else { return }
                guard done, self.allowed(self.epoch) else { self.revoke(); return }
                let complete = self.pending.removeFirst()
                self.committed = complete.seq
                self.expires = self.now+30
                self.submit()
                complete.replies.forEach { $0(true) }
            }
        }
    }
}

// AX metadata only. Never ask for AXValue, AXSelectedText, window titles,
// clipboard contents or a string around the cursor.
enum AXTarget {
    static func attr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element,name as CFString,&result) == .success ? result : nil
    }

    static func node(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let object = attr(element,name), CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
        return (object as! AXUIElement)
    }

    static func writable(_ element: AXUIElement, _ name: String) -> Bool {
        var ok = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element,name as CFString,&ok) == .success && ok.boolValue
    }

    static func unpack<T>(_ object: CFTypeRef?, _ type: AXValueType, _ initial: T) -> T? {
        guard let object, CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        var result = initial
        let ok = withUnsafeMutablePointer(to:&result) { AXValueGetValue(object as! AXValue,type,$0) }
        return ok ? result : nil
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let point = unpack(attr(element,kAXPositionAttribute),.cgPoint,CGPoint.zero),
              let size = unpack(attr(element,kAXSizeAttribute),.cgSize,CGSize.zero),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin:point,size:size)
    }

    static func parameter(_ element: AXUIElement, _ name: String, _ arg: CFTypeRef) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(element,name as CFString,arg,&result) == .success ? result : nil
    }

    static func range(_ value: CFTypeRef?) -> CFRange? {
        guard let r = unpack(value,.cfRange,CFRange()), r.location >= 0, r.length >= 0,
              r.location <= Int.max-r.length else { return nil }
        return r
    }

    static func pid(_ object: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(object,&pid) == .success, pid > 0 else { return nil }
        return pid
    }

    static func role(_ object: AXUIElement) -> String? {
        attr(object,kAXRoleAttribute) as? String
    }

    static func isEditor(_ object: AXUIElement) -> Bool {
        guard let role = role(object) else { return false }
        return role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole
    }

    // Some toolkits publish the active editor on the system or window
    // before the app. Never override another field (including a password)
    // with the hit-test result. The latter needs its own current focus bit.
    static func focused(app: AXUIElement, window: AXUIElement, system: AXUIElement,
                        hint: AXUIElement?) -> AXUIElement? {
        for parent in [app,system,window] {
            guard let current = node(parent,kAXFocusedUIElementAttribute) else { continue }
            if isEditor(current) { return current }
            guard let kind = role(current),
                  [kAXGroupRole,kAXToolbarRole,kAXWindowRole,kAXApplicationRole].contains(kind) else { return current }
        }
        guard let hint, isEditor(hint), attr(hint,kAXFocusedAttribute) as? Bool == true,
              let owner = node(hint,kAXWindowAttribute), CFEqual(owner,window) else { return nil }
        return hint
    }

    static func ownsFocus(_ field: AXUIElement, in window: AXUIElement) -> Bool {
        guard let owner = node(field,kAXWindowAttribute), CFEqual(owner,window) else { return false }
        return attr(field,kAXFocusedAttribute) as? Bool == true
    }

    // Treat an unsupported optional attribute differently from a failed
    // permission query. Do not silently downgrade an AX timeout to "safe".
    static func protection(_ object: AXUIElement) -> (subrole: String?, protected: Bool)? {
        var sub: CFTypeRef?
        switch AXUIElementCopyAttributeValue(object,kAXSubroleAttribute as CFString,&sub) {
        case .success:
            guard sub is String else { return nil }
        case .noValue, .attributeUnsupported: break
        default: return nil
        }
        var protected: CFTypeRef?
        switch AXUIElementCopyAttributeValue(object,"AXContainsProtectedContent" as CFString,&protected) {
        case .success:
            guard protected is Bool else { return nil }
        case .noValue, .attributeUnsupported: break
        default: return nil
        }
        return (sub as? String,protected as? Bool == true)
    }

    static func editorRoute(_ object: AXUIElement) -> TargetEditorRules.Route? {
        guard let role = role(object),
              role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole else { return nil }
        guard let safety = protection(object) else { return nil }
        let writableText = writable(object,kAXSelectedTextAttribute)
        let needsKeys = !writableText
        return TargetEditorRules.route(role:role,subrole:safety.subrole,
            enabled:attr(object,kAXEnabledAttribute) as? Bool,
            protected:safety.protected,
            textWritable:writableText,rangeWritable:needsKeys && writable(object,kAXSelectedTextRangeAttribute),
            focused:needsKeys && attr(object,kAXFocusedAttribute) as? Bool == true,
            valueWritable:needsKeys && writable(object,kAXValueAttribute),
            selection:needsKeys && range(attr(object,kAXSelectedTextRangeAttribute)) != nil,
            readOnly:attr(object,"AXReadOnly") as? Bool == true || attr(object,"AXEditable") as? Bool == false)
    }

    static func active(_ app: AXUIElement, window: AXUIElement, in bounds: CGRect) -> Bool {
        guard let frame = frame(window), bounds.insetBy(dx:-2,dy:-2).contains(frame),
              let current = node(app,kAXFocusedWindowAttribute), CFEqual(current,window),
              attr(app,kAXFrontmostAttribute) as? Bool == true else { return false }
        return true
    }

    // Child static labels may be returned by a hit-test. Do not jump to a
    // different input through an ancestor, even when both share a window.
    static func matches(_ hit: AXUIElement, _ editor: AXUIElement) -> Bool {
        if CFEqual(hit,editor) { return true }
        // Browser chrome and native toolbars sometimes hit a container.
        // The caller tests the field's own bounds. Only walk its actual
        // grouping ancestors, never search a toolbar's other children.
        if let kind = role(hit), [kAXGroupRole,kAXToolbarRole,kAXComboBoxRole].contains(kind) {
            var child = editor
            for _ in 0..<5 {
                guard let parent = node(child,kAXParentAttribute) else { break }
                if CFEqual(parent,hit) { return true }
                guard role(parent) == kAXGroupRole else { break }
                child = parent
            }
        }
        var current = hit
        for _ in 0..<6 {
            if CFEqual(current,editor) { return true }
            guard let kind = role(current), kind == kAXStaticTextRole || kind == kAXGroupRole,
                  let parent = node(current,kAXParentAttribute) else { return false }
            current = parent
        }
        return false
    }

    // Some custom views omit AXWindow. Prefer explicit ancestry. For a
    // detached text control require another exact hit in the focused
    // window on every validation, including immediately before typing.
    static func belongs(_ field: AXUIElement, to window: AXUIElement,
                        system: AXUIElement, point: CGPoint) -> Bool {
        if let owner = node(field,kAXWindowAttribute) { return CFEqual(owner,window) }
        guard let process = pid(window), pid(field) == process else { return false }
        var current = field
        for _ in 0..<12 {
            guard let parent = node(current,kAXParentAttribute) else { break }
            if CFEqual(parent,window) { return true }
            guard pid(parent) == process, role(parent) != kAXWindowRole else { return false }
            current = parent
        }
        guard let outer = frame(window), let inner = frame(field),
              outer.contains(inner), inner.contains(point) else { return false }
        var hit: AXUIElement?
        return AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&hit) == .success
            && hit.map { CFEqual($0,field) } == true
    }
}

// The two AX implementations are private to the serial worker. AX objects
// never escape it. Only the immutable rectangle and capability are read by UI.
private final class AXTargetBackend: TargetBackend, @unchecked Sendable {
    private(set) var miss = TargetFocus.Miss.window
    private lazy var system: AXUIElement = {
        let root = AXUIElementCreateSystemWide()
        // The system-wide object sets this process's default AX timeout.
        AXUIElementSetMessagingTimeout(root,0.05)
        return root
    }()

    private struct Window {
        let pid: pid_t
        let frame: CGRect
        let number: CGWindowID
    }
    private var recent = [Window]()

    private func candidates(_ bounds: CGRect) -> [Window] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String:Any]] else { return [] }
        return info.compactMap { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid > 0, pid != getpid(),
                  let number = row[kCGWindowNumber as String] as? CGWindowID,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let alpha = row[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let box = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation:box),
                  frame.width >= 96, frame.height >= 64, bounds.insetBy(dx:-2,dy:-2).contains(frame) else { return nil }
            return Window(pid:pid,frame:frame,number:number)
        }
    }

    private func match(_ candidate: Window, app: AXUIElement) -> AXUIElement? {
        guard let windows = AXTarget.attr(app,kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        let possible = windows.prefix(40).filter { win in
            guard let r = AXTarget.frame(win), abs(r.minX-candidate.frame.minX) < 2,
                  abs(r.minY-candidate.frame.minY) < 2, abs(r.width-candidate.frame.width) < 2,
                  abs(r.height-candidate.frame.height) < 2,
                  AXTarget.attr(win,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  AXTarget.attr(win,kAXMinimizedAttribute) as? Bool == false else { return false }
            return true
        }
        return possible.count == 1 ? possible[0] : nil
    }

    func activate(_ bounds: CGRect, permit: () -> Bool) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        _ = system
        let visible = candidates(bounds)
        let prior = recent.first { saved in visible.contains { $0.number == saved.number && $0.pid == saved.pid } }
        let preferred = visible.first { $0.number == prior?.number }
        for candidate in ([preferred].compactMap { $0 } + visible.filter { $0.number != preferred?.number }).prefix(6) {
            guard permit() else { return false }
            let app = AXUIElementCreateApplication(candidate.pid)
            guard let window = match(candidate,app:app) else { continue }
            if !AXTarget.active(app,window:window,in:bounds) {
                guard permit(), AXUIElementSetAttributeValue(app,kAXFrontmostAttribute as CFString,kCFBooleanTrue) == .success,
                      permit(), AXUIElementPerformAction(window,kAXRaiseAction as CFString) == .success else { return false }
                if AXTarget.writable(window,kAXMainAttribute), permit() {
                    _ = AXUIElementSetAttributeValue(window,kAXMainAttribute as CFString,kCFBooleanTrue)
                }
                guard AXTarget.active(app,window:window,in:bounds) else { return false }
            }
            remember(candidate)
            return true
        }
        return false
    }

    private func remember(_ window: Window) {
        recent.removeAll { $0.number == window.number }
        recent.insert(window,at:0)
        recent = Array(recent.prefix(16))
    }

    func editor(at point: CGPoint?, in bounds: CGRect) -> TargetEditor? {
        miss = .window
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let app = AXTarget.node(system,kAXFocusedApplicationAttribute),
              let pid = AXTarget.pid(app), pid != getpid(),
              let window = AXTarget.node(app,kAXFocusedWindowAttribute),
              let box = AXTarget.frame(window),
              AXTarget.active(app,window:window,in:bounds) else { return nil }
        if point == nil {
            miss = .validation
            guard let editor = WindowKeyboard(app:app,window:window,bounds:bounds,box:box,pid:pid),
                  editor.valid() else { return nil }
            return editor
        }
        var hit: AXUIElement?
        if let point {
            miss = .hit
            guard box.contains(point), bounds.contains(point),
                  AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&hit) == .success,
                  let hit, AXTarget.pid(hit) == pid else { return nil }
        }
        miss = .focus
        guard let field = AXTarget.focused(app:app,window:window,system:system,hint:hit) else { return nil }
        miss = .process
        guard AXTarget.pid(field) == pid else { return nil }
        miss = .hit
        if let hit, !AXTarget.matches(hit,field) { return nil }
        miss = .geometry
        let frame = AXTarget.frame(field)
        guard let visible = TargetEditorRules.visible(frame:frame,window:box,bounds:bounds,point:point,
                  ownedFocus:frame == nil && AXTarget.ownsFocus(field,in:window),
                  exactHit:hit.map { CFEqual($0,field) } == true) else { return nil }
        miss = .capability
        guard let route = AXTarget.editorRoute(field) else { return nil }
        miss = .validation
        let anchor = point ?? CGPoint(x:visible.midX,y:visible.midY)
        if let current = candidates(bounds).first(where:{ $0.pid == pid && $0.frame == box }) { remember(current) }
        var rect = visible
        if visible.height > 72 {
            let selection = AXTarget.range(AXTarget.attr(field,kAXSelectedTextRangeAttribute))
            var cursor = CFRange(location:selection?.location ?? 0,length:0)
            if selection != nil, let arg = AXValueCreate(.cfRange,&cursor),
               let caret = AXTarget.unpack(AXTarget.parameter(field,kAXBoundsForRangeParameterizedAttribute,arg),
                                           .cgRect,CGRect.zero),
               caret.height > 0, caret.height <= 72, visible.contains(CGPoint(x:caret.midX,y:caret.midY)) {
                rect = CGRect(x:visible.minX,y:caret.minY-4,width:visible.width,height:caret.height+8).intersection(visible)
            } else {
                rect = CGRect(x:visible.minX,y:anchor.y-20,width:visible.width,height:40).intersection(visible)
            }
        }
        let editor = AXTargetEditor(app:app,window:window,field:field,bounds:bounds,rect:rect,
                                    system:system,point:anchor,pid:pid,route:route,
                                    missingFrame:frame == nil)
        return editor.valid() ? editor : nil
    }
}

// Build a balanced pair for the verified process. No arbitrary key codes
// or Return. Check the event's own UTF-16 payload before dispatch
// so a long IME commit cannot be silently truncated or partially replayed.
enum TargetKey {
    static func post(_ op: TargetFocus.Edit, to pid: pid_t, permit: () -> Bool) -> Bool {
        guard pid > 0, let source = CGEventSource(stateID:.privateState),
              let (down,up) = events(op,source:source), CGPreflightPostEventAccess(),
              permit(), !IsSecureEventInputEnabled(),
              CGEventSource.flagsState(.combinedSessionState)
                .intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty else { return false }
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    static func events(_ op: TargetFocus.Edit, source: CGEventSource?) -> (CGEvent,CGEvent)? {
        guard op.valid(multiline:false) else { return nil }
        let binding: (Int, CGEventFlags)
        switch op {
        case .shortcut(let action): binding = action.binding
        case .backspace: binding = (kVK_Delete, [])
        case .insert: binding = (kVK_ANSI_A, [])
        case .newline: return nil
        }
        let key = CGKeyCode(binding.0)
        guard let down = CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:true),
              let up = CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:false) else { return nil }
        for event in [down,up] {
            event.flags = binding.1
            if case .insert(let text) = op {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength:units.count,unicodeString:units)
                var readback = [UniChar](repeating:0,count:units.count)
                var count = 0
                event.keyboardGetUnicodeString(maxStringLength:readback.count,actualStringLength:&count,unicodeString:&readback)
                guard count == units.count, readback == units else { return nil }
            }
        }
        return (down,up)
    }
}

// Only an explicit Pad keyboard request creates this receiver. The exact
// frontmost window must stay wholly inside the approved display. An app
// need not expose a text range, a writable AXValue or even a field frame.
private final class WindowKeyboard: TargetEditor, @unchecked Sendable {
    let multiline = false
    let rect: CGRect
    private let app, window: AXUIElement
    private var field: AXUIElement?
    private let pid: pid_t
    private let bounds: CGRect
    private let activity: [UInt32]

    // Distinguish a custom window without an AX child from an IPC error.
    private static func receiver(_ app: AXUIElement) -> (ok: Bool, field: AXUIElement?) {
        var raw: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&raw) {
        case .noValue, .attributeUnsupported: return (true,nil)
        case .success:
            guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return (false,nil) }
            return (true,(raw as! AXUIElement))
        default: return (false,nil)
        }
    }

    init?(app: AXUIElement, window: AXUIElement, bounds: CGRect, box: CGRect, pid: pid_t) {
        let current = Self.receiver(app)
        guard current.ok, AXTarget.pid(window) == pid else { return nil }
        self.app = app
        self.window = window
        self.field = current.field
        self.pid = pid
        self.bounds = bounds
        activity = AXTargetEditor.localActivity
        rect = TargetEditorRules.keyboardAnchor(window:box.intersection(bounds),
                                               field:current.field.flatMap(AXTarget.frame))
    }

    func valid() -> Bool { validate(rebind:false) }

    private func validate(rebind: Bool) -> Bool {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              AXTargetEditor.localActivity == activity, AXTarget.active(app,window:window,in:bounds) else { return false }
        let current = Self.receiver(app)
        guard current.ok else { return false }
        guard let fresh = current.field else { return field == nil }
        guard rebind || field.map({ CFEqual(fresh,$0) }) == true, AXTarget.pid(fresh) == pid else { return false }
        if let owner = AXTarget.node(fresh,kAXWindowAttribute), !CFEqual(owner,window) { return false }
        guard let safety = AXTarget.protection(fresh) else { return false }
        let isText = AXTarget.isEditor(fresh)
        let enabled = AXTarget.attr(fresh,kAXEnabledAttribute) as? Bool
        let allowed = TargetEditorRules.permitsKeyboard(
            subrole:safety.subrole,protected:safety.protected,
            readOnly:AXTarget.attr(fresh,"AXReadOnly") as? Bool == true,
            editable:isText ? AXTarget.attr(fresh,"AXEditable") as? Bool : nil,
            enabled:enabled,writableArea:enabled == false && AXTarget.role(fresh) == kAXTextAreaRole &&
                AXTarget.writable(fresh,kAXSelectedTextAttribute))
        if allowed && rebind { field = fresh }
        return allowed
    }

    func apply(_ op: TargetFocus.Edit, permit: () -> Bool) -> Bool {
        let posted = TargetKey.post(op,to:pid) {
            self.valid() && permit() && self.activity == AXTargetEditor.localActivity
        }
        if posted, case .shortcut(let key) = op, key.movesFocus {
            // Let the app process Tab, Esc or Command-L. Serialize the next
            // edit behind one same-window recheck on the AX queue only.
            Thread.sleep(forTimeInterval:0.045)
            if permit() { _ = validate(rebind:true) }
        }
        return posted
    }
}

private final class AXTargetEditor: TargetEditor, @unchecked Sendable {
    let rect: CGRect
    let multiline: Bool
    private let app, window, field, system: AXUIElement
    private let point: CGPoint
    private let pid: pid_t
    private let route: TargetEditorRules.Route
    private let bounds: CGRect
    private let missingFrame: Bool
    private let activity: [UInt32]

    // Only counters. A local click (including one in the same text field)
    // or local typing invalidates the grant without observing any keystrokes.
    static var localActivity: [UInt32] {
        [CGEventType.leftMouseDown,.rightMouseDown,.otherMouseDown,.keyDown].map {
            CGEventSource.counterForEventType(.hidSystemState,eventType:$0)
        }
    }

    init(app: AXUIElement, window: AXUIElement, field: AXUIElement, bounds: CGRect,
         rect: CGRect, system: AXUIElement, point: CGPoint, pid: pid_t,
         route: TargetEditorRules.Route, missingFrame: Bool) {
        self.app = app
        self.window = window
        self.field = field
        self.bounds = bounds
        self.rect = rect
        self.system = system
        self.point = point
        self.pid = pid
        self.route = route
        self.missingFrame = missingFrame
        self.multiline = route == .multilineSelection
        activity = Self.localActivity
    }

    func valid() -> Bool {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), activity == Self.localActivity,
              AXTarget.active(app,window:window,in:bounds),
              AXTarget.belongs(field,to:window,system:system,point:point),
              let current = AXTarget.focused(app:app,window:window,system:system,hint:field), CFEqual(current,field),
              AXTarget.editorRoute(field) == route else { return false }
        if let visible = AXTarget.frame(field) { return visible.intersects(rect) }
        return missingFrame && AXTarget.ownsFocus(field,in:window)
    }

    private func postKey(_ op: TargetFocus.Edit, permit: () -> Bool) -> Bool {
        TargetKey.post(op,to:pid) { self.valid() && permit() && self.activity == Self.localActivity }
    }

    func apply(_ op: TargetFocus.Edit, permit: () -> Bool) -> Bool {
        guard op.valid(multiline:multiline), valid() else { return false }
        if case .shortcut = op { return false }
        if route == .application { return postKey(op,permit:permit) }
        let replacement: String
        switch op {
        case .shortcut: return false
        case .insert(let value): replacement = value
        case .newline: replacement = "\n"
        case .backspace:
            guard let selection = AXTarget.range(AXTarget.attr(field,kAXSelectedTextRangeAttribute)) else { return false }
            if selection.length == 0 {
                if selection.location == 0 { return true }
                // AppKit returns a composed character range. Never subtract
                // one UTF-16 unit or read a substring out of another app.
                let range = AXTarget.parameter(field,kAXRangeForIndexParameterizedAttribute,
                                               NSNumber(value:selection.location-1))
                let previous = AXTarget.range(range)
                switch TargetEditorRules.backspace(cursor:selection.location,previous:previous,
                        rangeWritable:AXTarget.writable(field,kAXSelectedTextRangeAttribute)) {
                case .reject: return false
                case .key:
                    guard valid(), let current = AXTarget.range(AXTarget.attr(field,kAXSelectedTextRangeAttribute)),
                          current.length == 0, current.location == selection.location else { return false }
                    return postKey(.backspace,permit:permit)
                case .select: break
                }
                guard var previous, let encoded = AXValueCreate(.cfRange,&previous), permit(),
                      AXUIElementSetAttributeValue(field,kAXSelectedTextRangeAttribute as CFString,encoded) == .success,
                      let actual = AXTarget.range(AXTarget.attr(field,kAXSelectedTextRangeAttribute)),
                      actual.location == previous.location, actual.length == previous.length,
                      valid() else { return false }
            }
            replacement = ""
        }
        guard permit(), !IsSecureEventInputEnabled(), activity == Self.localActivity else { return false }
        return AXUIElementSetAttributeValue(field,kAXSelectedTextAttribute as CFString,replacement as CFString) == .success
    }
}
