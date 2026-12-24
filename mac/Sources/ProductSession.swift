import AppKit
import Combine
import CryptoKit

// The host is authoritative for the grant, selected display and editable focus.
// All cross-channel transitions serialize on the same actor as the input sink.
@MainActor
final class ProductSession: ObservableObject {
    typealias Screen = VideoShare.Screen
    private let video: VideoShare
    private let session: Session
    private let focus = TargetFocus()
    private var channel: ProductWire
    private var lan: ProductLAN?
    private weak var mesh: LiveMesh?
    private var gate = ProductGate()
    private var active = true
    private var greeted = false
    private var announced = false
    private var paused = false
    private var lastPing: TimeInterval = 0
    private var lastPong: TimeInterval = 0
    private var controlLease = ProductControlLease()
    private var needsRecovery = false
    private var activeTap: UInt32 = 0
    private var activeFocus: UInt32 = 0
    private var requestUntil: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var tokens = [UInt32:Screen]()
    private var nextToken: UInt32 = 0
    private var chosen: Screen? { tokens[gate.token] }
    private var end: ((String) -> Void)?
    private var cancel: (() -> Void)?
    private var phase: (() -> Void)?
    private var authorizedUntil: TimeInterval

    @Published private(set) var approved: [Screen]
    @Published private(set) var controlling = false
    @Published private(set) var asking = false
    @Published private(set) var target: Screen?
    @Published private(set) var message = "等待 Pad 选择屏幕"
    @Published private(set) var checking = false

    init(video: VideoShare, session: Session, scope: [Screen], secret: SymmetricKey,
         client: UInt64, mesh: LiveMesh?, end: @escaping (String) -> Void,
         cancel: @escaping () -> Void, phase: @escaping () -> Void) {
        self.video = video
        self.session = session
        self.mesh = mesh
        self.approved = scope
        self.channel = ProductWire(secret:secret,client:client)
        self.end = end
        self.cancel = cancel
        self.phase = phase
        self.authorizedUntil = ProcessInfo.processInfo.systemUptime+900
        self.lastPong = now
        wireFocus()
    }

    func begin(local: LiveEndpoint, peer: LiveEndpoint) throws {
        if let mesh {
            mesh.incomingRecord = { [weak self] in self?.receive($0) == true }
        } else {
            lan = try ProductLAN(local:local,peer:peer,accept:{ [weak self] in
                self?.receive($0) == true
            },ended:{ [weak self] in self?.fail() })
        }
        video.onGeneration = { [weak self] in self?.newTarget() }
        video.onTopology = { [weak self] in self?.topologyChanged() }
        video.onInputExpired = { [weak self] in self?.holdIfNeeded(at:$0,videoFresh:false) }
    }

    private func fail(_ reason: String = "会话通道中断，请重新扫码。") {
        guard active else { return }
        // No more mutations even if a failure occurs during an AX completion.
        active = false
        DispatchQueue.main.async { [weak self] in self?.end?(reason) }
    }

    func shutdown() {
        active = false
        mesh?.incomingRecord = nil
        lan?.stop()
        lan = nil
        video.onGeneration = nil
        video.onTopology = nil
        video.onInputExpired = nil
        video.product = false
        video.preferSpeed = false
        Session.cancelSwipeCheck(reset:true)
        focus.reset()
        end = nil
        cancel = nil
        phase = nil
        tokens.removeAll()
        approved = []
        target = nil
    }

    private func send(_ type: String,_ fields: [String:Any] = [:]) {
        guard active else { return }
        guard let data = channel.seal(type,fields),
              (mesh?.sendRecord(data) ?? lan?.send(data)) == true else { fail(); return }
    }

    private func notice(_ text: String) { send("notice",["message":text]) }

    private func wireFocus() {
        focus.allowed = { [weak self] epoch in
            guard let self, self.canInput(epoch), Session.tabletDesktopAvailable() else { return false }
            return AXIsProcessTrusted()
        }
        focus.onGrant = { [weak self] grant in
            guard let self, self.canInput(grant.epoch), self.activeTap == grant.tapID else { return }
            self.activeFocus = grant.focusID
            self.mesh?.phase(.focus)
            let box = grant.rect
            let rect = [box.minX, box.minY, box.width, box.height].map { Int(($0*100_000).rounded()) }
            self.send("focus",["epoch":grant.epoch,"tap":grant.tapID,"focus":grant.focusID,
                               "rect":rect,"multiline":grant.multiline])
        }
        focus.onRevoke = { [weak self] epoch,tap,key in
            guard let self else { return }
            if self.activeTap == tap { self.activeFocus = 0; self.activeTap = 0 }
            self.send("blur",["epoch":epoch,"tap":tap,"focus":key])
        }
        focus.onActivation = { [weak self] epoch,success in
            guard let self, self.canInput(epoch), !success else { return }
            self.notice("请点按目标屏幕上的窗口")
        }
    }

    func tapped(epoch: UInt32, id: UInt32, point: CGPoint) {
        guard canInput(epoch) else { return }
        activeTap = id
        activeFocus = 0
        if !AXIsProcessTrusted() {
            notice("Mac 端需要辅助功能权限")
            send("blur",["epoch":epoch,"tap":id,"focus":0])
            return
        }
        focus.tap(epoch:epoch,tapID:id,point:point)
    }

    func revokeEditor() { focus.revoke() }

    private func edit(_ m: ProductWire.Message) -> Bool {
        guard let epoch = m.epoch, let id = m.focus, let seq = m.seq, id != 0, seq != 0 else { return false }
        let op: TargetFocus.Edit
        switch m.op {
        case "insert":
            guard let text = m.text, (1...4096).contains(text.utf8.count) else { return false }
            op = .insert(text)
        case "backspace": op = .backspace
        case "newline": op = .newline
        default: return false
        }
        focus.edit(epoch:epoch,focusID:id,seq:seq,op:op) { [weak self] ok in
            self?.mesh?.phase(ok ? .edit : .deniedEdit)
            self?.send("edited",["epoch":epoch,"focus":id,"seq":seq,"ok":ok])
        }
        return true
    }

    private func receive(_ data: Data) -> Bool {
        guard active, let m = channel.open(data) else { return false }
        guard greeted else {
            guard m.t == "hi" else { return false }
            greeted = true
            mesh?.phase(.hello)
            lastPong = now
            announce()
            return true
        }
        switch m.t {
        case "pong": lastPong = now
        case "select":
            guard announced, let token = m.token, let request = m.id, let epoch = m.epoch else { return false }
            guard tokens[token] != nil, request > gate.request else { return true }
            guard epoch == video.epoch else {
                // A viewport update may have won the race with a selection.
                // Never silently rebind an old request to new geometry.
                resendScope()
                return true
            }
            guard gate.select(request,token:token) else { return false }
            paused = false
            reselect()
        case "frame":
            guard let id = m.id, let epoch = m.epoch, let frame = m.frame else { return false }
            mesh?.phase(.rendered)
            gate.render(id,epoch:epoch,frame:frame)
            unlock()
        case "pause":
            paused = true
            suspend()
            message = "Pad 已暂停操作"
        case "resume":
            guard gate.acceptsResume(id:m.id,epoch:m.epoch) else { return true }
            paused = false
            if chosen != nil { reselect() } else { announce() }
        case "verify":
            guard gate.matchesVerification(m), !checking, let target else { return true }
            guard canInput(gate.epoch), !session.running else {
                notice("暂时无法验证，请稍后重试")
                return true
            }
            guard canOfferVerification else {
                notice("请在 Mac 上验证此屏的三指切换")
                return true
            }
            guard !Session.canTargetSwipe(target.geometry) else {
                send("control",state())
                return true
            }
            guard let point = CGEvent(source:nil)?.location,
                  approved.contains(where:{ $0.id != target.id && $0.geometry.contains(point) }) else {
                notice("请先把鼠标移到另一块屏幕")
                return true
            }
            verifySwipe()
            if !checking { notice("暂时无法验证，请稍后重试") }
        case "ask":
            if !session.direct && !asking { asking = true; requestUntil = now+60 }
        case "quality":
            guard let speed = m.speed else { return false }
            if speed != video.preferSpeed {
                video.preferSpeed = speed
                if !paused && chosen != nil { reselect() }
            }
        case "blur":
            if m.epoch == video.epoch, m.tap == activeTap, m.focus == 0 || m.focus == activeFocus {
                revokeEditor()
            }
        case "edit": return edit(m)
        default: return false
        }
        return true
    }

    private func announce() {
        guard greeted, !announced, video.subscribed else { return }
        guard !approved.isEmpty, nextToken < UInt32(Int32.max)-16 else { fail("没有可共享的屏幕。"); return }
        tokens.removeAll()
        let displays: [[String:Any]] = approved.map { screen in
            nextToken += 1
            tokens[nextToken] = screen
            let label = screen.builtin ? "内建屏" : (approved.filter { !$0.builtin }.count == 1 ? "外接屏" : "外接屏 \(nextToken)")
            return ["token":nextToken,"name":label,"w":Int(screen.pixels.width),"h":Int(screen.pixels.height),
                    "x":Int(screen.geometry.minX),"y":Int(screen.geometry.minY)]
        }
        announced = true
        mesh?.phase(.offered)
        send("screens",["epoch":video.epoch,"live":session.direct,"screens":displays])
    }

    private func resendScope() {
        #if !LOOPBACK_TEST
        video.retireProductTarget()
        #endif
        suspend()
        announced = false
        tokens.removeAll()
        announce()
    }

    func updateScope(_ screens: [Screen]) {
        guard active else { return }
        guard !screens.isEmpty else { end?("已停止共享所有屏幕。"); return }
        guard screens.allSatisfy({ video.screens.contains($0) }) else { return }
        approved = screens
        resendScope()
    }

    private func topologyChanged() {
        Session.cancelSwipeCheck(reset:true)
        let remaining = video.screens.filter { display in approved.contains { $0.id == display.id } }
        guard !remaining.isEmpty else { end?("共享的显示器已断开。"); return }
        updateScope(remaining)
    }

    private func reselect() {
        guard active, !paused, let chosen else { return }
        suspend()
        #if !LOOPBACK_TEST
        guard video.recentFeedback else { needsRecovery = true; return }
        if !video.selectProduct(approved,first:chosen.id) {
            fail("显示器或共享权限已变化，请重新连接。")
        }
        #endif
    }

    func suspend() {
        controlLease.retire(at:now)
        gate.invalidate()
        checking = false
        cancel?()
        focus.reset()
        Session.cancelSwipeCheck()
        if target != nil { target = nil }
        if controlling { controlling = false }
    }

    func recovering() {
        // HELLO can race the first frame. Even a not-yet-rendered target
        // must be reconstructed after the next fresh control round trip.
        if gate.token != 0 && chosen != nil && video.sharing { needsRecovery = true }
        suspend()
        message = "网络波动，正在恢复…"
    }

    private var canOfferVerification: Bool {
        guard gate.ready, controlling, session.direct, !checking, !paused,
              approved.allSatisfy({ video.screens.contains($0) && CGDisplayIsInMirrorSet($0.id) == 0 &&
                  CGDisplayBounds($0.id) == $0.geometry }) else { return false }
        let displays = NSScreen.screens
        let ids = displays.compactMap {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }
        return ids.count == displays.count && allowsPadVerification(connected:ids,approved:approved.map(\.id),
                                                                   separateSpaces:NSScreen.screensHaveSeparateSpaces)
    }

    private func state(held: Bool? = nil) -> [String:Any] {
        let swipe = chosen.map { Session.canTargetSwipe($0.geometry) } ?? false
        return gate.state(live:session.direct,swipe:swipe,checking:checking,held:held,
                          verify:!swipe && canOfferVerification)
    }

    private func newTarget() {
        guard let screen = chosen, video.activeScreen == screen, !paused else { return }
        needsRecovery = false
        gate.target(video.epoch)
        mesh?.phase(.target)
        message = "等待 Pad 显示目标画面"
        send("target",state())
    }

    private func holdIfNeeded(at t: TimeInterval, videoFresh: Bool = true) {
        guard active, controlling, gate.ready,
              controlLease.holdIfNeeded(at:t,videoFresh:videoFresh) else { return }
        controlling = false
        mesh?.phase(.controlHeld)
        message = "控制已暂停，等待网络恢复…"
        // Keep a pending or already completed test on its original deadline.
        // A moving swipe and all edits must be retired immediately.
        checking = Session.pauseSwipeCheck()
        cancel?()
        focus.revoke()
        send("control",state(held:true))
    }

    func freshControl(_ t: TimeInterval, sentAt: TimeInterval, packet: LivePacket) -> Bool {
        guard active, !paused else { return false }
        let idle = packet.kind == .idle && packet.stroke == 0
        if !idle {
            guard gate.ready, session.direct,
                  (packet.pointer?.epoch ?? packet.swipeEpoch) == gate.epoch else { return false }
        }
        let sameDisplay = !controlLease.held || (gate.ready && session.direct && chosen != nil &&
            video.activeScreen == chosen && video.inputBounds(for:gate.epoch,at:t) != nil)
        switch controlLease.accept(at:t,sentAt:sentAt,idle:idle,sameDisplay:sameDisplay) {
        case .rejected: return false
        case .restored:
            controlling = true
            message = checking ? "正在验证此屏三指切换…" : "控制中"
            mesh?.phase(.controlRestored)
            send("control",state(held:false))
        case .fresh: break
        }
        if needsRecovery && !paused && chosen != nil && video.recentFeedback {
            needsRecovery = false
            reselect()
        }
        unlock()
        return true
    }

    private func unlock() {
        guard !paused, active, let screen = chosen, let frame = gate.frame, !gate.ready,
              video.inputBounds(for:gate.epoch,at:now) != nil,
              gate.unlock(epoch:video.epoch,sent:video.transmitted(frame),recent:controlLease.fresh(at:now))
        else { return }
        mesh?.phase(.unlocked)
        target = screen
        controlling = session.direct
        message = session.direct ? "控制中" : "仅查看"
        if session.direct {
            focus.select(epoch:video.epoch,bounds:screen.geometry,activate:true)
        }
        send("control",state())
    }

    func canInput(_ epoch: UInt32) -> Bool {
        active && controlling && session.direct && !paused && gate.ready && epoch == gate.epoch &&
            now < authorizedUntil && controlLease.fresh(at:now) && now-lastPong < 10 &&
            video.inputBounds(for:epoch,at:now) != nil
    }

    func allows(_ packet: LivePacket) -> Bool {
        guard let epoch = packet.pointer?.epoch ?? packet.swipeEpoch, canInput(epoch) else { return false }
        if packet.pointer == nil, packet.kind == .active, let screen = chosen,
           !session.tabletRunning && !Session.canTargetSwipe(screen.geometry) {
            notice("请在 Mac 上验证此屏的三指切换")
            return false
        }
        return true
    }

    func verifySwipe() {
        guard let target, canInput(gate.epoch), !checking, !session.running else { return }
        revokeEditor()
        checking = true
        let started = Session.beginSwipeCheck(target.geometry) { [weak self] result in
            guard let self else { return }
            self.checking = false
            self.message = result
            self.mesh?.phase(Session.canTargetSwipe(target.geometry) ? .swipeVerified : .swipeFailed)
            if self.active && self.gate.ready { self.send("control",self.state()) }
        }
        if !started {
            checking = false
            message = "请检查各显示器独立空间和辅助功能权限。"
            return
        }
        message = "15 秒内把鼠标留在另一屏，在 Pad 三指横滑一次。"
        mesh?.phase(.swipeStarted)
        send("control",state())
    }

    func setControl(_ allow: Bool) {
        if asking { asking = false }
        if allow == session.direct {
            if !allow { notice("Mac 未允许控制") }
            return
        }
        suspend()
        session.toggle()
        if session.direct != allow {
            if !allow { fail("无法撤销控制，已停止共享。"); return }
            notice("Mac 未允许控制")
            message = "请在「\(GestureAccessError.settingsPath)」允许控制。"
            // Existing view-only access still needs a fresh generation after suspend.
            if chosen != nil && !paused { reselect() } else if !paused { resendScope() }
            return
        }
        phase?()
        if !allow { Session.cancelSwipeCheck(reset:true) }
        if chosen != nil && !paused { reselect() } else { resendScope() }
    }

    func tick(_ t: TimeInterval) {
        guard active else { return }
        if t >= authorizedUntil || t-lastPong >= 10 { fail("连接已过期，请重新扫码。"); return }
        if greeted && t-lastPing >= 2 { lastPing = t; send("ping") }
        if asking && t >= requestUntil { asking = false; notice("Mac 未允许控制") }
        if (controlling || controlLease.held) && !session.direct { fail("控制权限已撤销。"); return }
        holdIfNeeded(at:t)
        if announced && !video.subscribed { fail("画面通道已断开。"); return }
        if announced && !video.sharing && chosen != nil && !paused && !needsRecovery {
            fail(video.note)
            return
        }
        announce()
        unlock()
    }
}
