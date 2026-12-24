import Darwin
import Foundation

// A missing setting selects LAN. An explicit, unreadable setting is always
// an error. Keep enrollment material out of argv, defaults and diagnostics.
struct MeshLaunch {
    // Only TL2 names a phone address. TL3 and TL4 carry the registration server
    // address and certificate pin instead, never a peer's network address.
    let phone: LiveEndpoint?
    let command: String
    let invitation: String
    var lightweight: Bool { invitation.hasPrefix("TL4|") || invitation.hasPrefix("TL5|") }
    var automaticTLS: Bool { invitation.hasPrefix("TL4|wan-auto|") || invitation.hasPrefix("TL5|") }
    var udp: Bool { automaticTLS && (invitation.hasSuffix("|udp|") || invitation.hasPrefix("TL5|")) }

    // The requested policy is not evidence of the path carrying packets.
    var routePolicy: String {
        if udp { return "直连优先，依次回退至 UDP、TCP 中继。本次会向 Cloudflare STUN 查询 UDP 映射。" }
        if automaticTLS {
            return "直连优先，失败时转中继。本次会向 Cloudflare STUN 查询 UDP 映射。"
        }
        if invitation.hasPrefix("TL3|wan-auto|") { return "自动选路" }
        if invitation.hasPrefix("TL2|direct|") || invitation.hasPrefix("TL3|wan-direct|") {
            return "仅直连"
        }
        return "仅中继"
    }

    func portEnvironment(_ env: [String:String]) throws -> [String:String] {
        let names = ["TOUCHLAB_ORIGIN_PORT","TOUCHLAB_PROXY_PORT"]
        guard phone == nil, names.contains(where:{ env[$0] != nil }) else { return [:] }
        var ports = [String:String]()
        for name in names {
            guard let value = env[name], let port = UInt16(value), port != 0, String(port) == value else {
                throw LabFailure("私网端口配置无效，请重新启动本次联调。")
            }
            ports[name] = value
        }
        guard ports[names[0]] != ports[names[1]] else {
            throw LabFailure("私网端口配置无效，请重新启动本次联调。")
        }
        return ports
    }

    // Match the helper and Android. Local test servers may use RFC1918.
    private static func serverAllowed(_ endpoint: LiveEndpoint) -> Bool {
        let v = UInt32(bigEndian:endpoint.host)
        switch v {
        case 0x00000000...0x00ffffff, 0x64400000...0x647fffff, // 0/8, carrier NAT
             0x7f000000...0x7fffffff, 0xa9fe0000...0xa9feffff, // loopback, link-local
             0xc0000000...0xc00000ff, 0xc6120000...0xc613ffff, // special use, benchmarking
             0xc0000200...0xc00002ff, 0xc6336400...0xc63364ff, 0xcb007100...0xcb0071ff, // documentation
             0xe0000000...0xffffffff: // multicast, reserved, broadcast
            return false
        default: return true
        }
    }

    // Named TL4 routes use a TLS routing name alongside the pinned IPv4 endpoint.
    // Keep this ASCII-only and reject empty labels, trailing dots and URL syntax.
    private static func relayNameAllowed(_ name: String) -> Bool {
        guard name.utf8.count <= 126,
              [".pinggy-free.link",".pinggy.link",".pinggy.io"].contains(where:{ name.hasSuffix($0) })
        else { return false }
        return name.split(separator:".",omittingEmptySubsequences:false).allSatisfy { label in
            let bytes = label.utf8
            return (1...63).contains(bytes.count) && bytes.first != 45 && bytes.last != 45 &&
                bytes.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    static func consume(path: String? = ProcessInfo.processInfo.environment["TOUCHLAB_MESH_FILE"]) throws -> MeshLaunch? {
        #if LOOPBACK_TEST && !DEVICE_TEST
        return nil
        #else
        guard let path else { return nil }
        let error = LabFailure("私网配置不可用。请重新生成本次联调文件并确认权限为 0600。")
        let fd = open(path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw error }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd,&info)==0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1, (1...1024).contains(info.st_size) else { throw error }
        var bytes = [UInt8](repeating:0,count:Int(info.st_size)+1)
        guard Darwin.read(fd,&bytes,bytes.count)==info.st_size else { throw error }
        bytes.removeLast()
        if bytes.last==10 { bytes.removeLast() }
        guard let line = String(bytes:bytes,encoding:.ascii) else { throw error }
        let fields = line.components(separatedBy:" ")
        func endpoint(_ address: String) -> LiveEndpoint? {
            var ip = in_addr()
            guard inet_pton(AF_INET,address,&ip)==1 else { return nil }
            let ep = LiveEndpoint(host:ip.s_addr)
            return ep.ip==address ? ep : nil
        }
        func valid(_ token: String) -> Bool {
            (16...192).contains(token.utf8.count) && token.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0==45 || $0==95
            }
        }
        guard (6...7).contains(fields.count), let port = UInt16(fields[1]), port>0, String(port)==fields[1],
              let server = endpoint(fields[2]), valid(fields[4]), valid(fields[5]), fields[4] != fields[5]
        else { throw error }
        let relayRoute = fields.count == 7 ? fields[6] : nil
        if let relayRoute {
            if relayRoute == "ip" || relayRoute == "udp" {
                // A literal marker selects the pinned public address without DNS.
                guard fields[0] == "wan-auto", !server.isPrivate,
                      port == 443 || port >= 1024 else { throw error }
            } else {
                guard fields[0] == "wan-auto" || fields[0] == "wan-relay",
                      port == 443, relayNameAllowed(relayRoute) else { throw error }
            }
        }
        let phone: LiveEndpoint?
        let version: String
        switch fields[0] {
        case "direct", "relay":
            guard server.isPrivate, let peer = endpoint(fields[3]), peer.isPrivate, peer != server else { throw error }
            phone = peer
            version = "TL2"
        case "wan-auto", "wan-direct", "wan-relay":
            let pin = fields[3].utf8
            guard serverAllowed(server), pin.count==64,
                  pin.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw error }
            phone = nil
            version = relayRoute == nil ? "TL3" : "TL4"
        default: throw error
        }
        // Consume only this validated regular file. Never unlink a symlink or
        // a different file installed at the same path while reading it.
        var current = stat()
        guard lstat(path,&current)==0, current.st_dev==info.st_dev, current.st_ino==info.st_ino,
              unlink(path)==0 else { throw error }
        let route = Array(fields.prefix(4))
        let suffix = Array(fields.dropFirst(6))
        let command = ["host"] + route + [fields[4]] + suffix
        let invitation = [version] + route + [fields[5]] + suffix
        return MeshLaunch(phone:phone,command:command.joined(separator:" "),
                          invitation:invitation.joined(separator:"|")+"|")
        #endif
    }
}

// STATS contains cumulative received bytes since the private channels opened.
// Classify the most recent nonempty interval, not the whole session. A brief
// fallback must not make every later direct interval look mixed.
struct MeshTraffic {
    private(set) var direct: UInt64 = 0, other: UInt64 = 0
    private(set) var relay: UInt64 = 0
    private(set) var route = "待确认"

    var status: String {
        "最近收包 · \(route)   累计  直连 \(direct) B  中继 \(relay) B  其他 \(other) B"
    }

    var report: String {
        "MAC_MESH direct=\(direct) relay=\(relay) other=\(other)"
    }

    mutating func record(_ fields: [String]) -> Bool {
        guard fields.count == 4, fields[0] == "STATS",
              let d = UInt64(fields[1]), String(d) == fields[1], d >= direct,
              let r = UInt64(fields[2]), String(r) == fields[2], r >= relay,
              let o = UInt64(fields[3]), String(o) == fields[3], o >= other else { return false }
        switch (d > direct, r > relay, o > other) {
        case (false, false, false): break
        case (true, false, false): route = "直连"
        case (false, true, false): route = "中继"
        case (false, false, true): route = "其他"
        default: route = "混合"
        }
        (direct, relay, other) = (d, r, o)
        return true
    }
}

// The sender can use the fast profile on a direct link or on UDP relay.
// Only the receive counters show which transport has actually delivered bytes.
struct MeshDatagrams {
    let enabled: Bool
    private(set) var fast: Bool?
    private(set) var expectedRelay: UInt64?
    private var udp: UInt64 = 0, tcp: UInt64 = 0
    private var route = Array(repeating:UInt64(0),count:6)
    private var acceptsRoute = false
    private var acceptsP2P = false
    private var discoSent: UInt64 = 0, discoReceived: UInt64 = 0
    private(set) var selection = "待确认"
    var selectedDirect: Bool { enabled && route[4] > route[5] }
    var canStart: Bool { !enabled || fast != nil }
    var status: String { enabled ? "\n本端视频选路 · \(selection)　累计中继收包  UDP \(udp) B  TCP \(tcp) B" : "" }
    var report: String { "TL_PHASE mac-udp \(udp) \(tcp) \(fast == true ? 1 : 0)" }

    init(enabled: Bool) { self.enabled = enabled }

    // ROUTE drives the sender in normal sessions too. Only the lab needs
    // the additional endpoint discovery sample or stdout diagnostics.
    func helperEnvironment(reporting: Bool) -> [String:String] {
        guard enabled else { return [:] }
        var flags = ["TOUCHLAB_ROUTE_STATS":"1"]
        if reporting { flags["TOUCHLAB_P2P_STATS"] = "1" }
        return flags
    }

    func relayCeiling(reporting: Bool, configuredPace: Int?) -> Int? {
        guard enabled && !selectedDirect else { return nil }
        return reporting ? configuredPace : 7_600_000
    }

    mutating func begin(_ line: String) -> Bool {
        guard enabled, fast == nil, line == "UDP 0" || line == "UDP 1" else { return false }
        fast = line == "UDP 1"
        return true
    }

    mutating func expect(_ relay: UInt64) -> Bool {
        guard enabled, fast != nil, expectedRelay == nil else { return false }
        expectedRelay = relay
        acceptsRoute = false
        acceptsP2P = false
        return true
    }

    mutating func record(_ fields: [String]) -> Bool {
        guard let total = expectedRelay, fields.count == 4, fields[0] == "UDPSTATS",
              let u = UInt64(fields[1]), String(u) == fields[1], u >= udp,
              let t = UInt64(fields[2]), String(t) == fields[2], t >= tcp,
              u <= total, total-u == t,
              fields[3] == "0" || fields[3] == "1" else { return false }
        (udp,tcp,fast) = (u,t,fields[3] == "1")
        expectedRelay = nil
        acceptsRoute = true
        return true
    }

    // touchmesh starts on the relay and alternates upgrade/fallback. Each
    // upgrade requires a successful video-sized direct challenge.
    mutating func routeReport(_ fields: [String]) -> String? {
        guard acceptsRoute, fields.count == 7, fields[0] == "ROUTE" else { return nil }
        var next = [UInt64]()
        for (prior,field) in zip(route,fields.dropFirst()) {
            guard field.utf8.count <= 12, let value = UInt64(field),
                  String(value) == field, value >= prior else { return nil }
            next.append(value)
        }
        guard next[4] <= next[1], next[5] <= next[4], next[4] - next[5] <= 1 else { return nil }
        acceptsRoute = false
        route = next
        selection = selectedDirect ? "P2P 直连" : (fast == true ? "UDP 中继" : "备用私网通道")
        acceptsP2P = true
        return "TL_PHASE mac-route " + route.map(String.init).joined(separator:" ")
    }

    mutating func p2pReport(_ fields: [String]) -> String? {
        guard acceptsP2P, fields.count == 7, fields[0] == "P2P" else { return nil }
        var next = [UInt64]()
        for field in fields.dropFirst() {
            guard field.utf8.count <= 12, let value = UInt64(field), String(value) == field else { return nil }
            next.append(value)
        }
        // Candidate and STUN snapshots can shrink after an interface change.
        guard next[2] >= discoSent, next[3] >= discoReceived, next[5] <= 2 else { return nil }
        (discoSent,discoReceived) = (next[2],next[3])
        acceptsP2P = false
        return "TL_PHASE mac-p2p " + next.map(String.init).joined(separator:" ")
    }
}

@MainActor
final class LiveMesh {
    enum Event { case up, ready, stats, failed(String) }
    enum Phase: String {
        case registered, ready, requested, approved, closed
        case confirm = "grant-confirm", scopeChanged = "grant-scope-changed"
        case hostExit = "host-terminating", hostSleep = "host-inactive"
        case noSTUN = "mac-discovery 0 0", noCandidate = "mac-discovery 1 0", hasCandidate = "mac-discovery 1 1"
        case hello = "session-hello", offered = "session-screens", target = "session-target"
        case rendered = "session-rendered", unlocked = "session-ready", focus = "session-focus"
        case keyboardResume = "session-keyboard-resume", keyboardRestored = "session-keyboard-restored"
        case keyboardRequest = "session-keyboard-request", keyboardGranted = "session-keyboard-granted"
        case focusMissing = "focus-missing", focusProcess = "focus-process", focusGeometry = "focus-geometry"
        case focusWindow = "focus-no-window", focusHit = "focus-no-match"
        case focusCapability = "focus-unsupported", focusValidation = "focus-invalid", focusElapsed = "focus-expired"
        case controlHeld = "session-control-held", controlRestored = "session-control-restored"
        case edit = "session-edited", deniedEdit = "session-rejected", swipeVerified = "session-swipe-ok"
        case swipeStarted = "session-swipe-started", swipeFailed = "session-swipe-disabled"
        case swipeUp = "session-swipe-up", swipeDown = "session-swipe-down"
        case subscribed = "video-subscribed"
        case shareApproved = "share-approved", captureStarted = "capture-started"
        case shareUnavailable = "share-unavailable", sharePermission = "share-permission", captureFailed = "capture-failed"
        case firstSent = "first-frame-sent", firstAck = "first-frame-ack"
        case liveOn = "live-on", preview = "preview", blocked = "live-blocked"
        case controlPermission = "live-permission", controlSetup = "live-unavailable"
        case paused = "video-paused", resumed = "video-resumed", shareEnded = "share-ended"
        case closePeer = "close-peer-bye", closeTimeout = "close-timeout", closeLocal = "close-local"
        case closeLock = "close-lock", closeHelper = "close-helper"
        case invalid = "error invalid", registration = "error registration", nopeer = "error nopeer"
        case path = "error path", channel = "error channel", io = "error io"

        // Only these static discovery records can reach stdout. A result
        // neither selects a route nor authorizes a connection.
        static func discovery(_ line: String, automaticTLS: Bool) -> Phase? {
            guard automaticTLS else { return nil }
            switch line {
            case "DISCOVERY 0 0": return .noSTUN
            case "DISCOVERY 1 0": return .noCandidate
            case "DISCOVERY 1 1": return .hasCandidate
            default: return nil
            }
        }
    }

    private let reporting: Bool
    func phase(_ value: Phase) {
        #if !DEVICE_TEST
        // The standalone probe reserves its first line for a private invitation.
        guard reporting else { return }
        print("TL_PHASE "+value.rawValue)
        fflush(stdout)
        #endif
    }

    func relayFlow(frames:Int, peak:Int, bytes:Int, ackMS:Int, blockedMS:Int, kbps:Int) {
        #if !DEVICE_TEST
        guard reporting && lightweight && (frames > 0 || blockedMS > 0) else { return }
        print("TL_PHASE flow \(frames) \(peak) \(bytes) \(ackMS) \(blockedMS) \(kbps)")
        fflush(stdout)
        #endif
    }

    func relayPipeline(images:Int, attempts:Int, dropped:Int, peakMS:Int, sendMS:Int, bytes:Int) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE pipeline \(images) \(attempts) \(dropped) \(peakMS) \(sendMS) \(bytes)")
        fflush(stdout)
        #endif
    }

    func relayStages(capture c: (Int,Int,Int,Int,Int,Int), encode e: (Int,Int,Int,Int,Int,Int),
                     admission a: (Int,Int,Int,Int,Int,Int), parallel p: (Int,Int,Int,Int,Int,Int)) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE capture \(c.0) \(c.1) \(c.2) \(c.3) \(c.4) \(c.5)")
        print("TL_PHASE encode \(e.0) \(e.1) \(e.2) \(e.3) \(e.4) \(e.5)")
        print("TL_PHASE admission \(a.0) \(a.1) \(a.2) \(a.3) \(a.4) \(a.5)")
        print("TL_PHASE parallel \(p.0) \(p.1) \(p.2) \(p.3) \(p.4) \(p.5)")
        fflush(stdout)
        #endif
    }

    func relayPredictions(_ v:(Int,Int,Int,Int,Int,Int), burst b:(Int,Int,Int,Int,Int,Int),
                          split s:(Int,Int,Int,Int,Int,Int)) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE train \(v.0) \(v.1) \(v.2) \(v.3) \(v.4) \(v.5)")
        print("TL_PHASE burst \(b.0) \(b.1) \(b.2) \(b.3) \(b.4) \(b.5)")
        print("TL_PHASE split \(s.0) \(s.1) \(s.2) \(s.3) \(s.4) \(s.5)")
        fflush(stdout)
        #endif
    }

    func relayIntake(_ v:(Int,Int,Int,Int,Int,Int)) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE intake \(v.0) \(v.1) \(v.2) \(v.3) \(v.4) \(v.5)")
        fflush(stdout)
        #endif
    }

    func relayScreen(source s:(Int,Int,Int,Int,Int,Int), display d:(Int,Int,Int,Int,Int,Int)) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE source \(s.0) \(s.1) \(s.2) \(s.3) \(s.4) \(s.5)")
        print("TL_PHASE display \(d.0) \(d.1) \(d.2) \(d.3) \(d.4) \(d.5)")
        fflush(stdout)
        #endif
    }

    func relayWindow(limit:Int, peak:Int, extra:Int, acks:Int, frameMS:Int, byteMS:Int) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE window \(limit) \(peak) \(extra) \(acks) \(frameMS) \(byteMS)")
        fflush(stdout)
        #endif
    }

    func relayDelivery(count:Int, peakMS:Int, kbps:Int, repairs:Int, oversized:Int, maxKey:Int) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE delivery \(count) \(peakMS) \(kbps) \(repairs) \(oversized) \(maxKey)")
        fflush(stdout)
        #endif
    }

    func relayRepair(unsent:Int, duplicates:Int, reserved:Int, waitMS:Int, requests:Int, packets:Int) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE repair \(unsent) \(duplicates) \(reserved) \(waitMS) \(requests) \(packets)")
        fflush(stdout)
        #endif
    }

    func relayLarge(_ k:(Int,Int,Int,Int,Int,Int)) {
        #if !DEVICE_TEST
        guard reporting && lightweight, k.0+k.1+k.2+k.3 > 0 else { return }
        print("TL_PHASE large \(k.0) \(k.1) \(k.2) \(k.3) \(k.4) \(k.5)")
        fflush(stdout)
        #endif
    }

    func relayRecovery(requests:Int, refreshes:Int, keys:Int, failures:Int, keyMS:Int, paceMS:Int) {
        #if !DEVICE_TEST
        guard reporting && lightweight else { return }
        print("TL_PHASE recovery \(requests) \(refreshes) \(keys) \(failures) \(keyMS) \(paceMS)")
        fflush(stdout)
        #endif
    }

    let peerLabel: String
    let lightweight: Bool
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var stopped = false
    private var ended = false
    private var up = false
    private let automaticTLS: Bool
    private var reportedDiscovery = false
    private(set) var ready = false
    private let routePolicy: String
    private var traffic = MeshTraffic()
    private var datagrams: MeshDatagrams
    private let configuredPace: Int? = {
        guard let text = ProcessInfo.processInfo.environment["TOUCHLAB_RELAY_VIDEO_BPS"],
              let value = Int(text), String(value) == text,
              (1_000_000...30_000_000).contains(value) else { return nil }
        return value
    }()
    var relayCeiling: Int? { datagrams.relayCeiling(reporting:reporting,configuredPace:configuredPace) }
    var udp: Bool { datagrams.enabled }
    var fast: Bool { datagrams.fast == true }
    private let update: (Event) -> Void

    var pathSummary: String {
        let incoming = traffic.route == "直连" ? "P2P 直连" : traffic.route
        guard udp else { return "最近收包 · \(incoming)" }
        return "画面发送 · \(datagrams.selection)　最近收包 · \(incoming)"
    }

    var status: String {
        "私网 · \(routePolicy)\n\(traffic.status)\(datagrams.status)"
    }

    var report: String { traffic.report }

    var incomingRecord: ((Data) -> Bool)?
    private let sessionWriter = DispatchQueue(label:"dev.leo.touchlab.session.writer",qos:.userInitiated)
    private var queued = 0
    func sendRecord(_ data: Data) -> Bool {
        guard !stopped, ready, (28...8192).contains(data.count), queued < 8 else { return false }
        queued += 1
        let writer = input.fileHandleForWriting
        sessionWriter.async { [weak self] in
            let line = "SESSION " + data.base64EncodedString() + "\n"
            let success = (try? writer.write(contentsOf:Data(line.utf8))) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.queued -= 1
                if !success && !self.stopped { self.update(.failed("会话通道已中断，请重新配对。")) }
            }
        }
        return true
    }

    init(_ config: MeshLaunch, port: UInt16, product: Bool = false, update: @escaping (Event) -> Void) throws {
        self.update = update
        lightweight = config.lightweight
        automaticTLS = config.automaticTLS
        datagrams = MeshDatagrams(enabled:config.udp)
        routePolicy = config.routePolicy
        peerLabel = config.phone?.ip ?? "私网设备"
        let failure = LabFailure("无法启动触界私网助手，请核对应用完整性。")
        #if DEVICE_TEST
        guard let path = ProcessInfo.processInfo.environment["TOUCHLAB_MESH_BIN"], path.hasPrefix("/") else {
            throw failure
        }
        process.executableURL = URL(fileURLWithPath:path)
        #else
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/touchmesh")
        #endif
        // Only the host credential is written into the helper's private pipe.
        let ports = try config.portEnvironment(ProcessInfo.processInfo.environment)
        reporting = !ports.isEmpty
        process.environment = ["HOME":NSHomeDirectory(),"TMPDIR":NSTemporaryDirectory(),"PATH":"/usr/bin:/bin"]
            .merging(ports) { _,new in new }
            .merging(datagrams.helperEnvironment(reporting:reporting)) { _,new in new }
        if product { process.environment?["TOUCHLAB_SESSION"] = "1" }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1)==0 else { phase(.io); throw failure }
        do { try process.run() } catch { phase(.io); throw failure }
        Task { await self.listen() }
        guard send(config.command), send("CONTROL \(port)") else { phase(.io); stop(); throw failure }
    }

    private func send(_ line: String) -> Bool {
        guard process.isRunning else { return false }
        do {
            try input.fileHandleForWriting.write(contentsOf:Data((line+"\n").utf8))
            return true
        } catch { return false }
    }

    func video(_ port: UInt16) -> Bool {
        guard !stopped, port != 0, process.isRunning else { return false }
        // Must precede the first SESSION message. Avoid mixing writes larger
        // than PIPE_BUF with VIDEO or STOP on the helper's input.
        let file = input.fileHandleForWriting
        sessionWriter.async { [weak self] in
            do { try file.write(contentsOf:Data("VIDEO \(port)\n".utf8)) }
            catch {
                DispatchQueue.main.async { [weak self] in
                    if let self, !self.stopped { self.update(.failed("画面通道初始化失败。")) }
                }
            }
        }
        return true
    }

    private func listen() async {
        do {
            for try await line in output.fileHandleForReading.bytes.lines {
                if !receive(line) {
                    if !stopped { phase(.io); update(.failed("私网助手返回了异常状态，连接已关闭。")) }
                    break
                }
            }
        } catch {}
        ended = true
        if !stopped { phase(.io); update(.failed("私网助手已退出，请重新配对。")) }
    }

    private func receive(_ line: String) -> Bool {
        if line.hasPrefix("SESSION ") {
            guard !stopped, ready, line.utf8.count <= 10932,
                  let bytes = Data(base64Encoded:String(line.dropFirst(8))),
                  (28...8192).contains(bytes.count) else { return false }
            return incomingRecord?(bytes) == true
        }
        let fields = line.components(separatedBy:" ")
        if datagrams.expectedRelay != nil || fields.first == "UDPSTATS" {
            guard ready, datagrams.record(fields) else { return false }
            #if !DEVICE_TEST
            if reporting {
                print(datagrams.report)
                print("TL_PHASE mac-traffic \(traffic.direct) \(traffic.relay) \(traffic.other)")
                fflush(stdout)
            }
            #endif
            if !stopped { update(.stats) }
            return true
        }
        if fields.first == "ROUTE" || fields.first == "P2P" {
            let discovery = fields.first == "P2P"
            let previous = datagrams.selection
            guard ready, !discovery || reporting,
                  let sample = discovery ? datagrams.p2pReport(fields) : datagrams.routeReport(fields)
            else { return false }
            #if !DEVICE_TEST
            if reporting {
                print(sample)
                fflush(stdout)
            }
            #endif
            if !stopped && previous != datagrams.selection { update(.stats) }
            return true
        }
        if fields.first == "STATS" {
            guard traffic.record(fields) else { return false }
            if udp { return ready && datagrams.expect(traffic.relay) }
            if !stopped { update(.stats) }
            return true
        }
        guard !stopped else { return true }
        if line=="UP", !up {
            up = true
            phase(.registered)
            update(.up)
        } else if up, !ready, !reportedDiscovery,
                  let result = Phase.discovery(line, automaticTLS:automaticTLS) {
            reportedDiscovery = true
            phase(result)
        } else if !ready, reportedDiscovery, fields.first == "UDP" {
            guard datagrams.begin(line) else { return false }
        } else if line=="READY 0 0", up, datagrams.canStart {
            if ready { return true }
            ready = true
            phase(.ready)
            update(.ready)
        } else if fields.count==2, fields[0]=="ERROR" {
            // Never interpolate arbitrary child output into a visible error.
            let message = ["invalid":"私网配置无效，请重新生成。",
                           "registration":"私网注册失败，请核对服务和一次性注册密钥。",
                           "nopeer":"未等到私网中的另一端，请重新配对。",
                           "path":"指定私网线路不可用，请检查直连或中继服务。",
                           "channel":"私网通道建立失败，请重新配对。",
                           "io":"私网传输中断，请重新配对。"]
            phase(Phase(rawValue:"error "+fields[1]) ?? .io)
            update(.failed(message[fields[1]] ?? "私网连接失败，请重新配对。"))
        } else { return false }
        return true
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        phase(.closed)
        incomingRecord = nil
        let file = input.fileHandleForWriting
        sessionWriter.async {
            try? file.write(contentsOf:Data("STOP\n".utf8))
            try? file.close()
        }
        // Give the helper time to close tsnet and flush its last counters.
        // Never wait synchronously on the UI or gesture queue.
        Task {
            try? await Task.sleep(nanoseconds:2_000_000_000)
            if process.isRunning { process.terminate() }
            try? await Task.sleep(nanoseconds:1_000_000_000)
            if process.isRunning { kill(process.processIdentifier,SIGKILL) }
        }
    }

    func finish() async {
        stop()
        for _ in 0..<350 {
            if ended && !process.isRunning { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
    }
}
