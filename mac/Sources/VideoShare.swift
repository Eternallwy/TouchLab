import AppKit
import Combine
import CryptoKit
import QuartzCore

// Request a fast compositor cadence only while the approved display is
// moving. The callback observes scheduling, not physical frame presentation.
@MainActor
private final class SwipeRefresh {
    private var link: CADisplayLink?
    private var until = 0.0
    private var lastTick: TimeInterval?
    private var activity: NSObjectProtocol?
    var display: ((TimeInterval) -> Void)?
    private(set) var ticks = 0, peak = 0

    func configure(_ id: CGDirectDisplayID) {
        stop()
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }), screen.maximumFramesPerSecond >= 90 else { return }
        let hz = Float(min(screen.maximumFramesPerSecond,120))
        let source = screen.displayLink(target:self,selector:#selector(refresh(_:)))
        // Keep the display link on the panel's fastest supported cadence
        // during motion only. The OS still chooses the actual refresh rate.
        source.preferredFrameRateRange = CAFrameRateRange(minimum:hz,maximum:hz,preferred:hz)
        source.isPaused = true
        source.add(to:.main,forMode:.common)
        link = source
    }

    func wake(_ now: TimeInterval) -> Bool {
        guard let link else { return false }
        // A series of Space changes can be ~750 ms apart. Keep the
        // compositor request warm through the settle and the next touch.
        until = now+0.85
        if link.isPaused {
            activity = ProcessInfo.processInfo.beginActivity(options:[.userInitiatedAllowingIdleSystemSleep,.latencyCritical],
                                                             reason:"触界 · 三指桌面切换")
            link.isPaused = false
        }
        // If scheduling slows down, bypass coalescing until ticks resume.
        return lastTick.map { now-$0 < 0.014 } ?? false
    }

    @objc private func refresh(_ source: CADisplayLink) {
        guard source === link else { return }
        let t = ProcessInfo.processInfo.systemUptime
        if t >= until { pause(); return }
        if let lastTick { peak = max(peak,Int((t-lastTick)*1000)) }
        lastTick = t
        ticks += 1
        display?(t)
    }

    func poll(_ t: TimeInterval) {
        if t >= until && activity != nil { pause() }
    }

    private func pause() {
        link?.isPaused = true
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        lastTick = nil
    }
    func stop() {
        pause()
        link?.invalidate()
        link = nil
        ticks = 0
        peak = 0
    }
    func resetCounts() { ticks = 0; peak = 0 }
}

// A pairing can open a control socket but cannot select or publish a display.
// Only a local confirmation freezes the permitted set for this share.
@MainActor
final class VideoShare: ObservableObject {
    struct Screen: Identifiable, Equatable {
        let id: CGDirectDisplayID
        let name: String
        var geometry: CGRect = .zero
        var rotation: Double = 0
        var pixels: CGSize = .zero
        var builtin: Bool = false
    }

    @Published private(set) var screens = [Screen]()
    @Published var selected: CGDirectDisplayID = 0
    @Published var allowSwitch = false
    @Published private(set) var sharing = false
    @Published private(set) var subscribed = false
    @Published private(set) var permissionNeeded = false
    @Published private(set) var note = "当前平板端仅支持手势。"
    @Published private(set) var stats = ""
    var port: UInt16 { socket?.local.port ?? 0 }
    var scope: [Screen] { screens.filter { allowSwitch || $0.id == selected } }
    private(set) var epoch: UInt32 = 1
    var onRetire: (() -> Void)?
    var onSubscribe: (() -> Void)?
    var recentFeedback: Bool { subscribed && suspendedAt == nil && now-heard < 1.2 }
    var product = false
    var preferSpeed = false
    var onGeneration: (() -> Void)?
    var onTopology: (() -> Void)?
    var onInputExpired: ((TimeInterval) -> Void)?
    var activeScreen: Screen? { sharing && allowed.indices.contains(index) ? allowed[index] : nil }
    func transmitted(_ number: UInt32) -> Bool { sender?.transmitted(number) == true }
    private let refresh = SwipeRefresh()
    var onDisplay: ((TimeInterval) -> Void)? {
        get { refresh.display }
        set { refresh.display = newValue }
    }
    private var changed = 0, buffered = 0, flushed = 0, expired = 0
    func beginSwipe(_ t: TimeInterval) { _ = refresh.wake(t) }
    func wakeDisplay(_ t: TimeInterval) -> Bool {
        changed += 1
        return refresh.wake(t)
    }
    func heldUpdate() { buffered += 1 }
    func displayUpdate(stale: Bool) {
        if stale { expired += 1 } else { flushed += 1 }
    }
    private weak var mesh: LiveMesh?
    var lightweight: Bool { mesh?.lightweight == true }
    private var reportedSend = false
    private var reportedAck = false
    private func reportStartup() {
        guard let mesh, !reportedAck, let state = sender?.startup else { return }
        if state.sent && !reportedSend { reportedSend = true; mesh.phase(.firstSent) }
        if state.acked { reportedAck = true; mesh.phase(.firstAck) }
    }
    private var lastControl: TimeInterval = 0
    private var suspendedAt: TimeInterval?
    func control(_ t: TimeInterval, recovering: Bool = false, acknowledgedAt: TimeInterval? = nil) {
        // An ACK for a response sent before suspension cannot unpause video.
        if recovering && lightweight { lastControl = 0 }
        if !recovering, let sent = acknowledgedAt, sent > (suspendedAt ?? 0) { lastControl = t }
        sender?.control(t,recovering:recovering)
    }
    private var confirmedAt: TimeInterval = 0
    private var allowed = [Screen]()
    private var index = 0
    private var socket: LiveSocket?
    private var key: SymmetricKey?
    private var peer: LiveEndpoint?
    private var target: LiveEndpoint?
    private var client: UInt64 = 0
    private var sequence: UInt64 = 0
    private var viewport: VideoViewport?
    private var pendingSize: VideoViewport?
    private var sizeAt: TimeInterval = 0
    private var viewportSequence: UInt64 = 0
    private var repairSequence: UInt64 = 0
    private var deliverySequence: UInt64 = 0
    private var heard: TimeInterval = 0
    private var lastStats: TimeInterval = 0
    private var lastKey: TimeInterval = 0
    private var queuedKey = false
    #if LOOPBACK_TEST && DEVICE_TEST && VIDEO_TEST
    var testKeyRequest: TimeInterval { lastKey }
    private(set) var testBurstAck = false
    #endif
    private var sender: VideoSender?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    #if !LOOPBACK_TEST
    private var capture: DeskCapture?
    private var observer: AnyCancellable?
    #endif

    private func confirmedForInput(at t: TimeInterval) -> Bool {
        confirmedAt > 0 && t-confirmedAt < 0.75
    }

    // Only the frozen, published display can receive direct touches. Selection
    // in the picker or an old subscription alone cannot authorize input.
    func inputBounds(for generation: UInt32, at t: TimeInterval) -> CGRect? {
        guard generation == epoch, subscribed, sharing, allowed.indices.contains(index),
              confirmedForInput(at:t), sender?.hasSentFrame == true else { return nil }
        #if LOOPBACK_TEST
        return index == 0 ? CGRect(x:0,y:0,width:1512,height:982) : CGRect(x:-2560,y:-120,width:2560,height:1440)
        #else
        let id = allowed[index].id
        guard CGDisplayIsActive(id) != 0, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
        let bounds = CGDisplayBounds(id)
        guard !product || (allowed[index].geometry == bounds && allowed[index].rotation == CGDisplayRotation(id))
        else { return nil }
        return bounds
        #endif
    }

    func connect(local: LiveEndpoint, peer: LiveEndpoint, key: SymmetricKey, client: UInt64, mesh: LiveMesh? = nil) {
        do {
            socket = try LiveSocket(LiveEndpoint(host:local.host)) { [weak self] in self?.read() }
        } catch { note = "画面通道未能开启，手势仍可使用。"; return }
        self.peer = peer
        self.mesh = mesh
        self.client = client
        self.key = key
        note = "等待平板接入画面通道…"
        #if !LOOPBACK_TEST
        updateScreens()
        observer = NotificationCenter.default.publisher(for:NSApplication.didChangeScreenParametersNotification)
            .receive(on:DispatchQueue.main).sink { [weak self] _ in self?.updateScreens() }
        #endif
    }

    func disconnect() {
        if sharing { stop() }
        #if !LOOPBACK_TEST
        observer = nil
        #endif
        socket?.stop()
        socket = nil
        peer = nil
        mesh = nil
        key = nil
        client = 0
        sequence = 0
        viewport = nil
        pendingSize = nil
        viewportSequence = 0
        repairSequence = 0
        deliverySequence = 0
        target = nil
        lastControl = 0
        subscribed = false
        allowSwitch = false
        screens = []
        selected = 0
        permissionNeeded = false
        note = "当前平板端仅支持手势。"
    }

    #if !LOOPBACK_TEST
    func updateScreens() {
        let current: [Screen] = NSScreen.screens.prefix(16).compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  CGDisplayIsActive(id) != 0, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
            let label = CGDisplayIsBuiltin(id) != 0 ? "内建屏幕" : screen.localizedName
            let mode = CGDisplayCopyDisplayMode(id)
            return Screen(id:id,name:"\(label) #\(id)",geometry:CGDisplayBounds(id),
                          rotation:CGDisplayRotation(id),
                          pixels:CGSize(width:mode?.pixelWidth ?? CGDisplayPixelsWide(id),
                                        height:mode?.pixelHeight ?? CGDisplayPixelsHigh(id)),
                          builtin:CGDisplayIsBuiltin(id) != 0)
        }
        guard screens != current else { return }
        if sharing && !product && !allowed.allSatisfy({ current.contains($0) }) {
            stop("显示器已变化，请重新选择共享范围。")
        }
        screens = current
        if !current.contains(where:{ $0.id == selected }) { selected = current.first?.id ?? 0 }
        if current.count < 2 { allowSwitch = false }
        if product { onTopology?() }
    }

    // A product connection has an explicit, frozen subset. A new target is
    // selected by its session token, never by the cursor or a rotation flag.
    func selectProduct(_ scope: [Screen], first: CGDirectDisplayID) -> Bool {
        guard product, subscribed, now-heard < 1.2, Session.tabletDesktopAvailable(),
              CGPreflightScreenCaptureAccess(), !scope.isEmpty, epoch < UInt32(Int32.max)-1,
              scope.allSatisfy({ screens.contains($0) }), scope.contains(where:{ $0.id == first })
        else { return false }
        if sharing {
            allowed = scope
            change(to:scope.firstIndex(where:{ $0.id == first })!)
        } else { begin(scope,first:first) }
        return true
    }

    func retireProductTarget() {
        guard sharing && product else { return }
        retire()
        allowed = []
        index = 0
        sharing = false
        stats = ""
        reply()
    }

    func start(_ approved: [Screen], first: CGDirectDisplayID) {
        updateScreens()
        guard !sharing, subscribed, now-heard < 1.2, Session.tabletDesktopAvailable(),
              approved == scope, selected == first, approved.contains(where:{ $0.id == first }) else {
            mesh?.phase(.shareUnavailable)
            note = "连接或显示器已变化，请重新确认。"
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            mesh?.phase(.sharePermission)
            if !permissionNeeded {
                DispatchQueue.global(qos:.userInitiated).async { _ = CGRequestScreenCaptureAccess() }
            }
            permissionNeeded = true
            note = "请在「录屏与系统录音」上半区允许触界 v\(labVersion)，按提示重开后再共享。"
            return
        }
        permissionNeeded = false
        begin(approved,first:first)
    }
    #elseif VIDEO_TEST
    // The test build has no capture source. Its only input is a synthetic bitstream.
    var testViewport: VideoViewport? { viewport }
    func startTest() {
        guard subscribed, !sharing else { return }
        screens = [Screen(id:1,name:"test A"),Screen(id:2,name:"test B")]
        begin(screens,first:1)
    }
    func submitTest(_ bytes: Data,_ idr: Bool,_ width: Int,_ height: Int) -> Bool {
        guard let sender, sender.encodingLimit().wait == 0 else { return false }
        sender.submit(bytes,idr,width,height)
        return true
    }
    #endif

    private func begin(_ permitted: [Screen], first: CGDirectDisplayID) {
        guard let i = permitted.firstIndex(where:{ $0.id == first }) else { return }
        allowed = permitted
        sharing = true
        mesh?.phase(.shareApproved)
        change(to:i)
    }

    private func change(to i: Int) {
        retire()
        index = i
        selected = allowed[i].id
        note = "正在共享 \(allowed[i].name)"
        stats = "等待平板确认…"
        onGeneration?()
        reply()
    }

    func stop(_ reason: String = "画面已停止，手势通道仍连接。") {
        guard sharing else { return }
        retire()
        mesh?.phase(.shareEnded)
        allowed = []
        index = 0
        sharing = false
        note = reason
        stats = ""
        reply()
    }

    private func retire() {
        refresh.stop()
        changed = 0; buffered = 0; flushed = 0; expired = 0
        pendingSize = nil
        reportStartup()
        reportedSend = false
        reportedAck = false
        onRetire?()
        suspendedAt = nil
        queuedKey = false
        confirmedAt = 0
        sender?.stop()
        sender = nil
        #if !LOOPBACK_TEST
        capture?.stop()
        capture = nil
        #endif
        epoch &+= 1
        lastKey = 0
    }

    private var wire: VideoWire? {
        guard let key else { return nil }
        return VideoWire(key:key,client:client,epoch:epoch,display:UInt8(index),count:UInt8(allowed.count))
    }
    private func reply() {
        guard let target, let data = wire?.status(sequence) else { return }
        socket?.write(data,to:target)
    }

    private func read() {
        guard let key, let peer, let socket else { return }
        socket.read { source,bytes in
            guard source.host == peer.host, source != peer, target == nil || target == source else { return }
            guard let f = VideoFeedback.parse(bytes,key:key,client:client) else {
                guard source == target, subscribed, suspendedAt == nil else { return }
                if let (seq,size) = VideoViewport.parse(bytes,key:key,client:client,epoch:epoch,
                                                       after:viewportSequence,through:sequence) {
                    viewportSequence = seq
                    updateViewport(size,at:now)
                } else if sharing, lightweight, let sender,
                          let request = VideoRepair.parse(bytes,key:key,client:client,epoch:epoch,
                                                         after:repairSequence,through:sequence) {
                    repairSequence = request.sequence
                    let t = now
                    guard t-heard < 0.36 else { return }
                    sender.repair(frame:request.frame,base:request.base,mask:request.mask,at:t)
                } else if sharing, lightweight, let sender,
                          let report = VideoDelivery.parse(bytes,key:key,client:client,epoch:epoch,
                                                          after:deliverySequence,through:sequence) {
                    let t = now
                    guard t-heard < 0.36 else { return }
                    deliverySequence = report.sequence
                    sender.delivery(report,at:t)
                }
                return
            }
            guard f.sequence > sequence, f.epoch <= epoch else { return }
            let t = now
            poll(t)
            target = source
            sequence = f.sequence
            // Old epochs can ask for the current status but cannot keep
            // an active stream alive or confirm a suspended one.
            if sharing && f.epoch != epoch && (sender != nil || suspendedAt != nil) {
                reply()
                return
            }
            heard = t
            if !subscribed {
                subscribed = true
                onSubscribe?()
                note = product ? "等待 Pad 选择共享屏幕。" : "实验模式仅用于预演和兼容检查。"
            }
            if sharing && f.epoch == epoch {
                if let paused = suspendedAt {
                    // Require a new display confirmation and a recent round
                    // trip on the original control channel. A stale SWITCH
                    // from before the interruption cannot select a screen.
                    guard lastControl > paused, t-lastControl < 0.30,
                          !f.wantsNextDisplay, Session.tabletDesktopAvailable() else {
                        reply()
                        return
                    }
                    suspendedAt = nil
                    onGeneration?()
                    mesh?.phase(.resumed)
                    note = "正在共享 \(allowed[index].name)"
                }
                confirmedAt = t
                #if LOOPBACK_TEST && DEVICE_TEST && VIDEO_TEST
                if f.lastFrame == 1 && f.lost == 0 && f.repaired >= 3 {
                    testBurstAck = true
                }
                #endif
                if !product && f.wantsNextDisplay && allowed.count > 1 {
                    change(to:(index+1) % allowed.count)
                    return
                }
                if let sender {
                    if f.wantsKey && !lightweight { requestKey(t) }
                    sender.renew(t,received:f.lastFrame,lost:f.lost,wantsKey:f.wantsKey)
                    reportStartup()
                } else { launch(t,lossBaseline:f.lost) }
            }
            reply()
        }
    }

    private func updateViewport(_ size: VideoViewport, at t: TimeInterval) {
        guard sharing, sender != nil else { viewport = size; return }
        // Variable refresh and transient intermediate sizes during rotation
        // must not repeatedly tear down a working decoder.
        if viewport?.width == size.width && viewport?.height == size.height {
            pendingSize = nil
            return
        }
        guard pendingSize?.width == size.width && pendingSize?.height == size.height else {
            pendingSize = size
            sizeAt = t
            return
        }
        guard t-sizeAt >= 0.25, t-heard < 0.35, allowed.indices.contains(index) else { return }
        viewport = size
        // Retire the old coordinate epoch, keep the approved screen and
        // require fresh normal feedback before starting the new stream.
        change(to:index)
    }

    private func requestKey(_ t: TimeInterval) {
        // Remember a request that landed inside the encoder cooldown.
        // Waiting for a second lost-frame report adds a full round trip.
        guard t-lastKey >= 0.10 else { queuedKey = true; return }
        queuedKey = false
        lastKey = t
        #if !LOOPBACK_TEST
        capture?.requestKeyframe()
        #endif
    }

    private func launch(_ t: TimeInterval, lossBaseline: UInt32) {
        guard let socket, let target, let wire else { return }
        let generation = epoch
        do {
            let output = VideoSender(fd:try socket.videoDescriptor(),target:target,wire:wire,lightweight:lightweight) { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.epoch == generation else { return }
                    self.requestKey(self.now)
                }
            }
            sender = output
            output.setFast(mesh?.fast == true, relayCeiling:mesh?.relayCeiling)
            output.renew(t,received:0,lost:lossBaseline)
            output.control(lightweight ? lastControl : t,recovering:false)
            lastKey = t
            lastStats = t
            stats = "等待首帧…"
            #if !LOOPBACK_TEST
            guard Session.tabletDesktopAvailable() else { stop("请解锁 Mac 后重新连接。"); return }
            let initial = output.encodingLimit()
            var size = viewport?.size
            if preferSpeed, let v = size, max(v.width,v.height) > 1920 {
                let scale = 1920.0 / Double(max(v.width,v.height))
                size = (Int(Double(v.width)*scale),Int(Double(v.height)*scale),v.hz)
            }
            let stream = DeskCapture(id:allowed[index].id,excludeHost:product,bitrate:initial.bitrate,
                                     lightweight:lightweight,initialFast:initial.fast,viewport:size,
                                     limit:output.encodingLimit,lookahead:output.lookaheadRate,handoff:output.handoffLimit,
                                     onFrame:output.submit) { [weak self] message in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.epoch == generation else { return }
                    self.mesh?.phase(.captureFailed)
                    self.stop(message)
                }
            }
            capture = stream
            if lightweight { refresh.configure(allowed[index].id) }
            stream.start()
            #endif
            mesh?.phase(.captureStarted)
        } catch { mesh?.phase(.captureFailed); stop("画面通道启动失败，请重新配对。") }
    }

    func poll(_ t: TimeInterval) {
        refresh.poll(t)
        guard subscribed else { return }
        if let mesh, mesh.udp { sender?.setFast(mesh.fast, relayCeiling:mesh.relayCeiling) }
        reportStartup()
        if t-heard >= 6 || (suspendedAt.map { t-$0 >= 5 } ?? false) {
            subscribed = false
            if sharing { stop() }
            note = "画面通道中断，请检查平板连接。"
            return
        }
        if sharing && suspendedAt == nil && t-heard >= 1 {
            // Revoke the old stream immediately. Keep only the approved
            // display scope during a bounded interruption, never its pixels.
            retire()
            suspendedAt = t
            mesh?.phase(.paused)
            note = "画面已暂停，等待原设备重新确认…"
            stats = ""
            return
        }
        // read() polls before accepting fresh feedback. A delayed packet
        // must not silently bridge a lapse in the input lease between ticks.
        if product && confirmedAt > 0 && !confirmedForInput(at:t) {
            confirmedAt = 0
            onInputExpired?(t)
        }
        if queuedKey && sender != nil && t-lastKey >= 0.10 { requestKey(t) }
        guard let sender, t-lastStats >= 1 else { return }
        let elapsed = t-lastStats
        lastStats = t
        let (n,bytes,drops,size) = sender.sample()
        if lightweight {
            #if !LOOPBACK_TEST
            if let c = capture?.counts.sample() {
                mesh?.relayScreen(source:(c.incoming,c.superseded,c.idle,c.queueMS,c.source.peakMS,c.sourceMS),
                                  display:(changed,buffered,flushed,expired,refresh.ticks,refresh.peak))
                mesh?.relayIntake((c.callbackGapMS,c.idleGaps,c.ptsGaps,
                                   c.lookaheadMisses,c.lookaheadRetries,c.lookaheadRecovered))
                changed = 0; buffered = 0; flushed = 0; expired = 0
                refresh.resetCounts()
                mesh?.relayPipeline(images:c.images,attempts:c.attempts,dropped:c.dropped,
                                    peakMS:c.peakMS,sendMS:sender.packetTimeMS(),bytes:bytes)
                let prediction = sender.predictionSample()
                mesh?.relayPredictions(prediction.train,burst:prediction.burst,split:prediction.split)
                mesh?.relayStages(capture:(c.capture.peakMS,c.capture.atLeast50,c.capture.atLeast250,
                                           c.replacedVT,c.replacedOther,c.newestMS),
                                  encode:(c.encode.peakMS,c.encode.atLeast50,c.encode.atLeast250,
                                          c.callbacks,Int(c.callbackSeconds*1000),Int(c.cadenceSeconds*1000)),
                                  admission:sender.admissionSample(),
                                  parallel:(c.parallel,c.depth,c.reordered,c.held,c.outputMS,c.outputs))
            }
            #endif
            let s = sender.relaySample()
            mesh?.relayFlow(frames:n,peak:s.count,bytes:s.bytes,ackMS:s.ackMS,
                            blockedMS:s.blockedMS,kbps:s.kbps)
            let w = sender.windowSample()
            mesh?.relayWindow(limit:w.limit,peak:w.peak,extra:w.extra,acks:w.acks,frameMS:w.frameMS,byteMS:w.byteMS)
            let d = sender.deliverySample()
            mesh?.relayDelivery(count:d.count,peakMS:d.peakMS,kbps:d.kbps,
                                repairs:d.repairs,oversized:d.oversized,maxKey:d.maxKey)
            let p = sender.repairSample()
            mesh?.relayRepair(unsent:p.unsent,duplicates:p.duplicates,reserved:p.reserved,
                              waitMS:p.waitMS,requests:p.requests,packets:p.packets)
            let r = sender.recoverySample()
            mesh?.relayLarge(sender.keySample())
            mesh?.relayRecovery(requests:r.requests,refreshes:r.refreshes,keys:r.keys,
                                failures:r.failures,keyMS:r.keyMS,paceMS:r.paceMS)
        }
        if size.isEmpty { return }
        let value = n == 0 && drops == 0 ? "\(size) · 已连接，暂无新帧" :
            String(format:"%@ · 发送 %.0f 帧/秒 · %.1f Mbps · 跳过 %d 帧",size,Double(n)/elapsed,
                   Double(bytes)*8/elapsed/1_000_000,drops)
        if value != stats { stats = value }
    }
}
