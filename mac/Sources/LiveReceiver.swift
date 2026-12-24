import AppKit
import Combine
import CoreImage
import CryptoKit
import Darwin

@MainActor
final class PointerMeter: ObservableObject {
    struct Reading: Equatable {
        let sample: PointerPayload
        let phase: String
    }
    @Published var reading: Reading?
}

@MainActor
final class LiveReceiver: ObservableObject {
    enum Stage { case off, joining, inviting, pending, connected }
    @Published private(set) var stage: Stage = .off
    @Published private(set) var note = ProcessInfo.processInfo.environment["TOUCHLAB_MESH_FILE"] == nil
        ? "请将 Mac 和平板接入同一局域网。" : "已选择私网联调，开始配对时接入。"
    @Published private(set) var meshStatus: String?
    private(set) var mesh: LiveMesh?
    private var meshCode = ""
    @Published private(set) var product: ProductSession?
    private(set) var productMode = false
    private var service: PairingServiceClient?
    private var room: PairingServiceClient.Room?
    private var leaseUntil: TimeInterval = 0
    private var renewAt: TimeInterval = 0
    private var renewing = false
    @Published private(set) var approving = false
    var secondsRemaining: Int { max(0,Int(ceil(deadline-now))) }
    private var pasteboardChange: Int?
    var invitation: String {
        guard stage == .inviting else { return "" }
        return (productMode ? "TLP1|" : "") + (mesh == nil ? "TL1|\(address.replacingOccurrences(of:":",with:"|"))|\(code)" : meshCode)
    }
    let video = VideoShare()
    private var wantsVideo = false
    private(set) var supportsPointer = false
    let pointerMeter = PointerMeter()
    @Published private(set) var pointing = false
    private let driver = PointerDriver()
    #if LOOPBACK_TEST
    private(set) var previewSteps = [PointerStep]()
    #endif
    #if LOOPBACK_TEST && DEVICE_TEST
    var devicePeer: UInt32?
    var deviceReply: ((LivePacket,LivePacket.Kind,TimeInterval) -> Void)?
    private(set) var deviceSentBye = false
    #endif
    private lazy var pointer = PointerStream { [unowned self] step,live in
        #if LOOPBACK_TEST
        guard !live else { throw LabFailure("回环只能预演") }
        try self.driver.send(step,live:false)
        self.previewSteps.append(step)
        #else
        try self.driver.send(step,live:live)
        #endif
    }
    private var order = LiveInputOrder()
    @Published private(set) var stats = ""
    private(set) var invitationID = UUID()
    private(set) var address = ""
    private(set) var code = ""
    private(set) var qr: NSImage?
    private(set) var peer = ""
    private weak var session: Session?
    private var socket: LiveSocket?
    private var timer: DispatchSourceTimer?
    private var key: SymmetricKey?
    private var endpoint: LiveEndpoint?
    private var client: UInt64 = 0
    private var inbound: UInt64 = 0
    private var outbound: UInt64 = 0
    private var approvedAfter: UInt64 = 0
    private var modeAfter: UInt64 = 0
    private var sent = [TimeInterval](repeating:0,count:512)
    private var deadline: TimeInterval = 0
    private var heard: TimeInterval = 0
    private var stroke = LiveStroke()
    private var swipePacer = TabletDisplayPacer()
    private var windowStart: TimeInterval = 0
    private var count = 0
    private var lastUpdate: TimeInterval = 0
    private var largestGap: TimeInterval = 0
    private var lastLockCheck: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var desktopOK: Bool {
        #if LOOPBACK_TEST
        return session?.direct == false
        #else
        return Session.tabletDesktopAvailable()
        #endif
    }

    func startProduct(_ session: Session) {
        guard stage == .off, !session.running, !session.trackingPointer else { return }
        productMode = true
        #if !LOOPBACK_TEST
        video.updateScreens()
        #endif
        if ProcessInfo.processInfo.environment["TOUCHLAB_MESH_FILE"] == nil {
            do {
                if let settings = try PairingServiceClient.load() {
                    let provider = try PairingServiceClient(settings)
                    let id = UUID()
                    invitationID = id
                    service = provider
                    stage = .joining
                    note = "正在创建临时连接…"
                    Task {
                        let startTime = now
                        do {
                            let room = try await provider.create()
                            guard invitationID == id, stage == .joining else {
                                try? await provider.end(room)
                                return
                            }
                            self.room = room
                            leaseUntil = startTime+Double(room.ttl)
                            launch(session,room:room)
                        } catch {
                            if invitationID == id { close(error.localizedDescription) }
                        }
                    }
                    return
                }
            } catch { note = error.localizedDescription; return }
        }
        launch(session)
    }

    func start(_ session: Session) {
        guard stage == .off, !session.running, !session.trackingPointer else { return }
        productMode = false
        launch(session)
    }

    private func launch(_ session: Session, room: PairingServiceClient.Room? = nil) {
        self.session = session
        session.disconnectTablet()
        guard desktopOK else { if stage != .off { close("请先在 Mac 本机登录并解锁。") }; note = "请先在 Mac 本机登录并解锁。"; return }
        do {
            let config: MeshLaunch?
            if let room {
                config = MeshLaunch(phone:nil,command:room.command,invitation:room.invitation)
            } else { config = try MeshLaunch.consume() }
            let loopback = LiveEndpoint(host:inet_addr("127.0.0.1"))
            #if LOOPBACK_TEST && DEVICE_TEST
            if let devicePeer {
                guard LiveEndpoint(host:devicePeer).isPrivate, config == nil || config?.phone?.host == devicePeer
                else { throw LabFailure("测试机与私网配置不符。") }
            } else {
                // The address-free probe mode must never fall back to LAN.
                guard let config, config.phone == nil else { throw LabFailure("公网预演需要 TL3 或 TL4 私网配置。") }
            }
            #endif
            #if LOOPBACK_TEST && !DEVICE_TEST
            let selected = loopback
            #else
            guard let selected = config == nil ? LiveEndpoint.localNetwork() : loopback else {
                throw LabFailure("没有可用的局域网 IPv4 地址，请连接 Wi-Fi 或有线网络。")
            }
            #endif
            let id = UUID()
            invitationID = id
            let sock = try LiveSocket(selected) { [weak self] in
                guard let self, self.invitationID == id else { return }
                self.drain()
            }
            socket = sock
            address = "\(sock.local.ip):\(sock.local.port)"
            let secret = SymmetricKey(size:.bits128)
            key = secret
            code = secret.withUnsafeBytes { $0.map { String(format:"%02x",$0) }.joined() }
            peer = ""
            stroke = LiveStroke()
            order = LiveInputOrder()
            pointer.reset()
            #if LOOPBACK_TEST
            previewSteps = []
            #endif
            client = 0
            inbound = 0
            outbound = 0
            lastLockCheck = now
            if let config {
                stage = .joining
                deadline = now + 40
                note = "正在接入私网，接入后将显示本次配对码。"
                meshCode = config.invitation + code
                mesh = try LiveMesh(config,port:sock.local.port,product:productMode) { [weak self] event in
                    guard let self, self.invitationID==id, self.stage != .off else { return }
                    switch event {
                    case .up:
                        if self.stage == .joining { self.invite() }
                    case .ready:
                        if self.stage == .inviting { self.note = "私网两端已就绪，等待平板请求连接。" }
                    case .stats: self.meshStatus = self.mesh?.status
                    case .failed(let reason): self.close(reason,phase:.closeHelper)
                    }
                }
                meshStatus = mesh?.status
            } else { invite() }
            let tick = DispatchSource.makeTimerSource(queue:.main)
            tick.schedule(deadline:.now() + .milliseconds(50),repeating:.milliseconds(50),leeway:.milliseconds(5))
            tick.setEventHandler { [weak self] in
                guard let self, self.invitationID == id else { return }
                self.check(self.now)
            }
            timer = tick
            tick.resume()
        } catch {
            if stage == .off { note = error.localizedDescription }
            else { close(error.localizedDescription,notify:false) }
        }
    }

    private func invite() {
        deadline = min(now + 120,room == nil ? .infinity : leaseUntil)
        note = "配对码 2 分钟内有效，请用触界扫码。"
        stage = .inviting
        qr = Self.makeQR(invitation)
    }

    func copyInvitation() {
        guard stage == .inviting, mesh != nil, !invitation.isEmpty else { return }
        let board = NSPasteboard.general
        board.prepareForNewContents(with:.currentHostOnly)
        if board.setString(invitation,forType:.string) {
            pasteboardChange = board.changeCount
            note = "已复制本次私网配对码。收到请求或停止配对后会清除该副本。"
        } else { note = "复制失败，请用触界扫码。" }
    }

    private func clearInvitation() {
        if let change = pasteboardChange, NSPasteboard.general.changeCount == change {
            NSPasteboard.general.clearContents()
        }
        pasteboardChange = nil
        meshCode = ""
        qr = nil
        code = ""
    }

    static func makeQR(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name:"CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8),forKey:"inputMessage")
        filter.setValue("M",forKey:"inputCorrectionLevel")
        guard let raw = filter.outputImage else { return nil }
        let box = raw.extent.insetBy(dx:-4,dy:-4)
        let white = CIImage(color:CIColor.white).cropped(to:box)
        let img = raw.samplingNearest().composited(over:white).transformed(by:CGAffineTransform(scaleX:8,y:8))
        guard let cg = CIContext(options:[.useSoftwareRenderer:true]).createCGImage(img,from:img.extent)
        else { return nil }
        return NSImage(cgImage:cg,size:img.extent.size)
    }

    func authorize(_ id: UUID, displays: Set<CGDirectDisplayID>, control: Bool) {
        guard productMode, id == invitationID, stage == .pending, !approving, !displays.isEmpty else { return }
        mesh?.phase(.confirm)
        #if !LOOPBACK_TEST
        let shown = video.screens
        video.updateScreens()
        guard shown == video.screens else {
            mesh?.phase(.scopeChanged)
            note = "显示器已变化，请重新勾选屏幕。"
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            mesh?.phase(.sharePermission)
            note = "需允许屏幕与系统音频录制。"
            DispatchQueue.global().async { _ = CGRequestScreenCaptureAccess() }
            return
        }
        #endif
        let scope = video.screens.filter { displays.contains($0.id) }
        guard scope.count == displays.count else {
            mesh?.phase(.scopeChanged)
            note = "显示器已变化，请重新勾选屏幕。"
            return
        }
        if control && !CGPreflightPostEventAccess() {
            mesh?.phase(.controlPermission)
            note = "请在「\(GestureAccessError.settingsPath)」允许控制，或改为仅查看。"
            _ = CGRequestPostEventAccess()
            return
        }
        if let service, let room {
            approving = true
            Task {
                let stamp = now
                do {
                    let ttl = try await service.activate(room)
                    guard invitationID == id, stage == .pending, now < deadline else { return }
                    leaseUntil = stamp + Double(ttl)
                    renewAt = stamp + 20
                    approving = false
                    finishApproval(id,scope:scope,control:control)
                } catch { if invitationID == id { close(error.localizedDescription) } }
            }
        } else { finishApproval(id,scope:scope,control:control) }
    }

    func approve(_ id: UUID) {
        guard !productMode else { return }
        finishApproval(id,scope:[],control:false)
    }

    private func finishApproval(_ id: UUID, scope: [VideoShare.Screen], control: Bool) {
        guard id == invitationID, stage == .pending else { return }
        let t = now
        guard desktopOK, t < deadline, t-heard < 2 else { close("配对请求已过期，请重试。",phase:.closeTimeout); return }
        session?.disconnectTablet()
        if productMode {
            guard supportsPointer, wantsVideo, !scope.isEmpty,
                  scope.allSatisfy({ video.screens.contains($0) }) else {
                close("该设备或共享范围已变化，请重新连接。")
                return
            }
            if control {
                session?.toggle()
                guard session?.direct == true else { close("无法开启控制，请检查辅助功能权限。"); return }
            }
            video.product = true
        }
        approvedAfter = outbound
        modeAfter = outbound
        heard = t
        windowStart = t
        lastUpdate = 0
        count = 0
        largestGap = 0
        if wantsVideo, let socket, let endpoint, let key {
            video.onRetire = { [weak self] in
                self?.swipePacer = TabletDisplayPacer()
                self?.cancelPointer()
                self?.product?.suspend()
            }
            video.onDisplay = { [weak self] in self?.displayTick($0) }
            video.onSubscribe = { [weak self] in self?.mesh?.phase(.subscribed) }
            video.connect(local:socket.local,peer:endpoint,key:key,client:client,mesh:mesh)
            if let mesh, !mesh.video(video.port) {
                mesh.phase(.channel)
                close("私网画面通道启动失败，请重新配对。",phase:.closeHelper)
                return
            }
        }
        supportsPointer = supportsPointer && video.port != 0
        if productMode {
            guard supportsPointer, let socket, let endpoint, let key, let session else {
                close("画面通道创建失败。")
                return
            }
            let owner = ProductSession(video:video,session:session,scope:scope,secret:key,client:client,
                mesh:mesh,end:{ [weak self] message in self?.close(message) },
                cancel:{ [weak self] in self?.cancelGesture() },
                phase:{ [weak self] in self?.modeChanged() })
            product = owner
            pointer.onTap = { [weak owner] in owner?.tapped(epoch:$0,id:$1,point:$2) }
            do { try owner.begin(local:socket.local,peer:endpoint) }
            catch { close("无法启动有序会话通道。"); return }
        }
        stage = .connected
        mesh?.phase(.approved)
        if productMode && control { mesh?.phase(.liveOn) }
        note = productMode ? "等待 Pad 显示共享画面。" : "平板已连接，默认预演。"
        stats = supportsPointer ? "共享画面后可预演点按、拖动、滚动与缩放" : "等待平板滑动"
        reply(.ready)
    }

    func stop() { close("已停止接收，重新连接需再次配对。") }

    private func close(_ message: String, notify: Bool = true, phase: LiveMesh.Phase = .closeLocal) {
        guard stage != .off else { return }
        mesh?.phase(phase)
        approving = false
        renewing = false
        pointer.onTap = nil
        product?.shutdown()
        product = nil
        video.product = false
        if let service, let room { Task { try? await service.end(room) } }
        service = nil
        room = nil
        leaseUntil = 0
        cancelPointer()
        video.onRetire = nil
        video.onDisplay = nil
        swipePacer = TabletDisplayPacer()
        video.onSubscribe = nil
        video.disconnect()
        wantsVideo = false
        supportsPointer = false
        session?.disconnectTablet()
        if notify { reply(.closed) }
        timer?.cancel()
        timer = nil
        socket?.stop()
        socket = nil
        key = nil
        clearInvitation()
        mesh?.stop()
        mesh = nil
        meshStatus = nil
        endpoint = nil
        client = 0
        session = nil
        stroke = LiveStroke()
        order = LiveInputOrder()
        address = ""
        peer = ""
        stats = ""
        stage = .off
        note = message
    }

    private var sink: LiveStroke.Sink { sinkForUpdate(nil) }

    private func sinkForUpdate(_ receipt: TimeInterval?) -> LiveStroke.Sink {
        { [weak self] step,p,v in
            guard let self, let session = self.session else { return false }
            if step == .update, let receipt, !v, session.tabletRunning, session.direct, session.live {
                let now = self.now
                if self.video.wakeDisplay(now), now-receipt < 0.40 {
                    if !self.swipePacer.immediate(p,after:session.fraction,at:now) {
                        self.video.heldUpdate()
                        return true
                    }
                } else { self.swipePacer = TabletDisplayPacer() }
            } else { self.swipePacer = TabletDisplayPacer() }
            if self.productMode && step == .begin {
                guard let bounds = self.video.inputBounds(for:self.video.epoch,at:self.now),
                      session.tablet(step,p,vertical:v,target:bounds) else { return false }
            } else if !session.tablet(step,p,vertical:v) { return false }
            if self.productMode && session.direct && v && step == .end {
                self.mesh?.phase(p < 0 ? .swipeUp : .swipeDown)
            }
            // Warm the approved display on an accepted horizontal begin.
            // The first position still bypasses coalescing.
            if step == .begin, receipt != nil, !v, session.direct, session.live {
                self.video.beginSwipe(self.now)
            }
            return true
        }
    }

    private func displayTick(_ t: TimeInterval) {
        guard swipePacer.waiting else { return }
        // No tick can begin/finish a stroke, renew its lease or cross a
        // mode/display boundary. Terminals always supply their own position.
        guard let p = swipePacer.tick(at:t), stage == .connected, stroke.current != 0,
              let session, session.direct, session.live, session.tabletRunning,
              !productMode || product?.canInput(video.epoch) == true,
              !session.tabletVertical else { video.displayUpdate(stale:true); return }
        guard session.tablet(.update,p,vertical:false) else { cancelGesture(); return }
        video.displayUpdate(stale:false)
    }
    private func cancelPointer() {
        if pointerMeter.reading != nil { stats = pointing ? "本轮触控已取消" : "" }
        pointer.cancel()
        if pointing { pointing = false }
        if pointerMeter.reading != nil { pointerMeter.reading = nil }
    }
    func cancelGesture() {
        swipePacer = TabletDisplayPacer()
        cancelPointer()
        stroke.cancel(sink)
        if session?.tabletRunning == true { session?.stop() }
    }
    // Only the Mac confirmation for this exact connection may enable input.
    func confirmLive(_ id: UUID) {
        guard !productMode, stage == .connected, invitationID == id, let session, !session.direct else { return }
        guard !session.running, !pointing else {
            note = "平板手势还没结束。请先抬手，再开启实测。"
            mesh?.phase(.blocked)
            return
        }
        guard Session.tabletDesktopAvailable() else {
            note = "请先在 Mac 登录并解锁，再开启实测。"
            mesh?.phase(.blocked)
            return
        }
        session.toggle()
        if session.direct {
            modeChanged()
            session.detail = "实测中。点「停止联调」或在触界窗口按 Esc 断开。停止共享后仍可使用多指手势。"
        } else {
            note = session.detail
            mesh?.phase(session.needsGestureAccess ? .controlPermission : .controlSetup)
        }
    }

    // Retire the entire stroke if it
    // was already in flight before the tablet saw the new mode.
    func modeChanged() {
        guard stage == .connected else { return }
        cancelGesture()
        order.modeChanged()
        modeAfter = outbound
        mesh?.phase(session?.direct == true ? .liveOn : .preview)
        note = session?.direct == true ? "实测已开，平板手势会控制桌面。" : "已切回预演。"
    }
    private func check(_ t: TimeInterval) {
        guard stage != .off else { return }
        if t-lastLockCheck >= 0.25 {
            lastLockCheck = t
            guard desktopOK else { close("Mac 会话已锁定或不再活跃。",phase:.closeLock); return }
        }
        if let service, let room {
            if t >= leaseUntil { close("本次服务租约已过期。"); return }
            if stage == .connected && !renewing && t >= renewAt {
                let id = invitationID
                renewing = true
                Task {
                    do {
                        let ttl = try await service.renew(room)
                        guard invitationID == id, stage == .connected else { return }
                        renewing = false
                        guard now < leaseUntil else { close("本次服务租约已过期。"); return }
                        leaseUntil = t + Double(ttl)
                        renewAt = t + min(20,Double(ttl)/2)
                    } catch {
                        guard invitationID == id, stage == .connected else { return }
                        renewing = false
                        if let failure = error as? PairingServiceClient.Failure,
                           failure == .expired || failure == .rejected {
                            close("本次服务授权已结束。")
                        } else { renewAt = now + 4 }
                    }
                }
            }
        }
        if stage == .connected {
            // Let the client's six-second recovery finish before retiring the
            // pairing. A held button still expires independently after 350 ms.
            if t-heard >= 7 { close("平板连接中断，实测已关闭。",phase:.closeTimeout); return }
            video.poll(t)
            product?.tick(t)
            if let epoch = pointer.epoch, pointer.expire(t) || video.inputBounds(for:epoch,at:t) == nil {
                cancelPointer()
                stats = "触控已中断，已结束本轮。请重新落指。"
            }
            if stroke.expire(t,sink) { note = "手势中断，已取消。请重新落指。" }
        } else if stage == .joining && t >= deadline {
            mesh?.phase(.registration)
            close("私网接入超时，请重新生成本次联调配置。",phase:.closeTimeout)
        } else if t >= deadline || (stage == .pending && t-heard > 2) {
            close("配对已过期，请重新开始。",phase:.closeTimeout)
        }
    }

    private func drain() {
        guard let socket, let key else { return }
        socket.read { source,bytes in
            if let mesh = self.mesh {
                guard mesh.ready, source.host == inet_addr("127.0.0.1") else { return }
            }
            #if LOOPBACK_TEST && DEVICE_TEST
            guard self.mesh != nil || source.host == self.devicePeer else { return }
            #endif
            guard self.stage != .off, self.stage != .joining, self.endpoint == nil || self.endpoint == source,
                  let p = LivePacket.fromClient(bytes,key:key), p.seq > self.inbound,
                  self.client == 0 || self.client == p.client else { return }
            let t = self.now
            self.check(t)
            if self.stage != .off { self.receive(p,source,t) }
        }
    }

    private func receive(_ p: LivePacket, _ from: LiveEndpoint, _ t: TimeInterval) {
        if stage == .inviting {
            guard p.kind == .hello, productMode == (p.position == 3) else { return }
            endpoint = from
            client = p.client
            peer = mesh?.peerLabel ?? from.ip
            clearInvitation()
            #if !LOOPBACK_TEST
            if productMode { video.updateScreens() }
            #endif
            stage = .pending
            mesh?.phase(.requested)
            deadline = t + 60
            if room != nil { leaseUntil = deadline }
            note = "请核对平板，60 秒内允许或拒绝。"
        }
        if p.kind == .bye {
            #if LOOPBACK_TEST && DEVICE_TEST
            deviceSentBye = true
            #endif
            close("平板已断开，实测已关闭。",notify:false,phase:.closePeer)
            return
        }
        if p.kind == .hello {
            guard productMode == (p.position == 3) else { return }
            if stage == .pending {
                wantsVideo = p.position >= 1
                supportsPointer = p.position >= 2
            } else if p.position < 2 && supportsPointer {
                cancelPointer()
                supportsPointer = false
            }
            // If both WAIT and READY were lost before legacy fallback, a
            // retry without video must not receive a port it did not request.
            if stage == .connected && p.position == 0 && video.port != 0 { video.disconnect() }
            inbound = p.seq
            var ready: LivePacket.Kind = .ready
            if stage == .connected {
                // HELLO retires previous input but does not renew the pairing.
                // Require a recent round trip before accepting more actions.
                cancelGesture()
                modeAfter = outbound
                video.control(t,recovering:true)
                product?.recovering()
                if let id = p.recoveryStroke, let session {
                    ready = order.seal(id,live:session.direct,stroke:stroke)
                }
            } else {
                heard = t
            }
            reply(stage == .connected ? ready : .waiting,
                  recoveryID:ready == .ready ? 0 : p.recoveryStroke ?? 0)
            return
        }
        // An action must acknowledge a recent response emitted *after* local approval.
        // The freshness test uses only the Mac clock, even when device clocks differ.
        guard stage == .connected, p.ack > approvedAfter, p.ack <= outbound,
              outbound - p.ack < UInt64(sent.count) else { return }
        let receipt = sent[Int(p.ack % UInt64(sent.count))]
        let ack = p.checkAck(age:t-receipt,mesh:mesh != nil)
        guard ack != .expired else {
            // The first sample of a new stroke can itself arrive late.
            // Remember its id without extending either lease.
            if productMode && p.stroke > order.latest { order.retire(p.stroke) }
            return
        }
        guard p.kind == .idle || p.stroke != 0 else { return }
        inbound = p.seq
        heard = t
        // Delayed idle must never drive, terminate or prolong a gesture.
        if ack == .heartbeat {
            video.control(t,acknowledgedAt:productMode ? nil : receipt)
            reply(.echo,p)
            return
        }
        if productMode {
            guard let product else { return }
            guard product.freshControl(t,sentAt:receipt,packet:p) else {
                // A probe needs an echo to acknowledge after a hold. An
                // interrupted action must never become a new touch on retry.
                if p.stroke == 0 { reply(.echo,p) }
                else {
                    order.retire(p.stroke)
                    reply(.aborted,p)
                }
                return
            }
            if p.stroke > 0 && !product.allows(p) { reply(.aborted,p); return }
        } else if p.swipeEpoch != nil { return }
        video.control(t,acknowledgedAt:receipt)
        // All gestures on this pairing share one monotonically increasing
        // stroke number. A delayed packet cannot reclaim the other recognizer.
        if p.stroke > 0 {
            let previous = order.latest
            guard order.admit(p,live:session?.direct == true)
            else { reply(.aborted,p); return }
            if p.stroke > previous {
                product?.revokeEditor()
                if p.pointer != nil { stroke.cancel(sink) } else { cancelPointer() }
            }
        }
        if p.stroke != 0 && p.ack <= modeAfter {
            stroke.reject(p.stroke)
            pointer.reject(p.stroke)
            reply(.aborted,p)
            return
        }
        if let input = p.pointer {
            receivePointer(p,input,at:t)
            return
        }
        if p.kind == .idle && pointer.running { cancelPointer() }
        if p.kind == .active && p.stroke != stroke.current {
            guard desktopOK else { close("请解锁 Mac 后重新连接。",phase:.closeLock); return }
            lastUpdate = 0
        }
        let kind = stroke.handle(p,at:t,sink:sinkForUpdate(p.kind == .active ? receipt : nil))
        reply(kind,p)
        if p.kind == .active && kind == .echo {
            count += 1
            if lastUpdate != 0 { largestGap = max(largestGap,t-lastUpdate) }
            lastUpdate = t
        }
        if t-windowStart >= 1 || (count > 0 && (p.kind == .end || p.kind == .cancel)) {
            if count > 0 {
                stats = String(format:"收到 %d 帧 · 最大间隔 %.1f ms",count,largestGap * 1000)
            }
            windowStart = t
            largestGap = 0
            count = 0
        }
    }

    private func receivePointer(_ p: LivePacket, _ input: PointerPayload, at t: TimeInterval) {
        guard let session, supportsPointer, p.live == session.direct, !session.running,
              let bounds = video.inputBounds(for:input.epoch,at:t) else {
            pointer.reject(p.stroke)
            cancelPointer()
            reply(.aborted,p)
            return
        }
        if p.stroke != pointer.current && !desktopOK {
            close("Mac 会话已锁定或不再活跃。",phase:.closeLock)
            return
        }
        do {
            let result = try pointer.handle(p,bounds:bounds,live:session.direct,at:t)
            reply(result,p)
            if pointing != pointer.running { pointing = pointer.running }
            let phase = result == .echo ? "进行中" : result == .finished && p.kind != .pointerCancel ? "完成" : "取消"
            let reading = PointerMeter.Reading(sample:input,phase:phase)
            if pointerMeter.reading != reading { pointerMeter.reading = reading }
            let label = "\(session.direct ? "实测" : "预演") · 平板 · \(input.action.title) · \(phase)"
            if stats != label { stats = label }
        } catch {
            cancelPointer()
            if case PointerDriver.Failure.denied = error {
                session.tabletAccessLost()
                order.modeChanged()
                modeAfter = outbound
                note = "控制权限不可用，已切回预演。"
            }
            stats = error.localizedDescription
            session.log("\(input.action.title) · \(stats)")
            reply(.aborted,p)
        }
    }

    private func reply(_ kind: LivePacket.Kind, _ input: LivePacket? = nil, recoveryID: UInt32 = 0) {
        guard let key,let endpoint,let socket else { return }
        outbound += 1
        let axis: UInt8 = kind.isReady && supportsPointer ? (productMode ? 3 : 2) : input?.pointer != nil ? 0 : input?.axis ?? 0
        let out = LivePacket(kind:kind,axis:axis,live:stage == .connected && session?.direct == true,
                             client:client,seq:outbound,ack:inbound,stroke:input?.stroke ?? recoveryID,
                             position:kind.isReady ? Int32(video.port) : input?.position ?? 0)
        guard let bytes = try? out.encrypted(key) else { return }
        sent[Int(outbound % UInt64(sent.count))] = now
        socket.write(bytes,to:endpoint)
        if mesh != nil, input?.kind == .end, kind == .finished || kind == .aborted {
            // Re-send the exact receipt, never a new seq or fresh credential.
            // A new request, HELLO, mode switch or connection supersedes it.
            let id = invitationID, start = now
            for delay in [75,175,375] {
                DispatchQueue.main.asyncAfter(deadline:.now() + .milliseconds(delay)) { [weak self] in
                    guard let self, self.stage == .connected, self.invitationID == id,
                          self.inbound == out.ack, self.outbound == out.seq, self.modeAfter < out.seq,
                          self.session?.direct == out.live, self.now-start <= Double(delay+40)/1000
                    else { return }
                    self.socket?.write(bytes,to:endpoint)
                }
            }
        }
        #if LOOPBACK_TEST && DEVICE_TEST
        if let input, input.stroke != 0 { deviceReply?(input,kind,now) }
        #endif
    }
}
