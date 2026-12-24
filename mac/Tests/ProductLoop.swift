import CryptoKit
import Darwin
import Foundation

// Drop control datagrams for the 762 ms gap seen in the field. Simulate an
// unchanged, confirmed display. Only the real lease can admit the first tap.
private struct ControlGap {
    var lease = ProductControlLease()
    var sent: [UInt64:TimeInterval] = [:]
    var silentUntil: TimeInterval?
    var restored = false
    var tapped = false

    mutating func answer(_ packet: LivePacket) -> LivePacket? {
        let now = ProcessInfo.processInfo.systemUptime
        let kind: LivePacket.Kind
        if packet.kind == .hello {
            precondition(sent.isEmpty && packet.position == 3, "unexpected renegotiation")
            kind = .ready
        } else {
            guard packet.kind != .bye, let receipt = sent[packet.ack] else { return nil }
            if let end = silentUntil {
                _ = lease.holdIfNeeded(at:now,videoFresh:true)
                if now < end { return nil }
            }
            let idle = packet.kind == .idle
            let result = lease.accept(at:now,sentAt:receipt,idle:idle,sameDisplay:true)
            if idle {
                if silentUntil == nil { silentUntil = now + 0.762 }
                if result == .restored { restored = true }
                kind = .echo
            } else {
                precondition(packet.kind == .pointerEnd && packet.pointer?.epoch == 19)
                precondition(restored && result == .fresh, "Pad resumed before the host")
                tapped = true
                kind = .finished
            }
        }
        let seq = UInt64(sent.count + 1)
        sent[seq] = now
        return LivePacket(kind:kind,axis:kind.isReady ? 3 : 0,live:true,client:packet.client,
                          seq:seq,ack:packet.seq,stroke:packet.stroke,position:kind.isReady ? 32012 : packet.position)
    }
}

// Real Swift listener and Java wire formats. No real display or injection.
@main @MainActor
struct ProductLoop {
    static func main() async throws {
        let secret = SymmetricKey(size:.bits128)
        let key = secret.withUnsafeBytes { $0.map { String(format:"%02x",$0) }.joined() }
        let host = LiveEndpoint(host:inet_addr("127.0.0.1"))
        var cipher = ProductWire(secret:secret,client:11)
        var udp: LiveSocket!
        var lan: ProductLAN!
        var granted = false, edited = false, revoked = false
        var expectedSwipes: [UInt32:(axis:UInt8,position:Int32,epoch:UInt32)] = [
            8:(1,30_000,18), 9:(2,-70_000,19), 10:(2,70_000,19)
        ]
        var gate = ProductGate()
        var ignoredDuplicate = false
        var enabled = false
        var gap = ControlGap()
        udp = try LiveSocket(host) {
            udp.read { peer,data in
                guard let packet = LivePacket.fromClient(data,key:secret) else { return }
                if packet.client == 11 {
                    guard let expected = expectedSwipes[packet.stroke], packet.kind == .active,
                          packet.axis == expected.axis, packet.vertical == (expected.axis == 2),
                          packet.position == expected.position, packet.swipeEpoch == expected.epoch else { return }
                    expectedSwipes.removeValue(forKey:packet.stroke)
                } else if let reply = gap.answer(packet), let bytes = try? reply.encrypted(secret) {
                    udp.write(bytes,to:peer)
                }
            }
        }
        lan = try ProductLAN(local:udp.local,peer:host,accept:{ data in
            guard let msg = cipher.open(data) else { return false }
            if msg.t == "hi" {
                guard msg.manualKeyboard == true, gate.select(1,token:7) else { return false }
                gate.target(18)
                return lan.send(cipher.seal("target",["epoch":18,"id":1,"token":gate.token])!)
            }
            if msg.t == "resume" {
                guard msg.id == 1, msg.epoch == 18 else { return false }
                if gate.acceptsResume(id:msg.id,epoch:msg.epoch) {
                    guard msg.n == 2 else { return false }
                    gate.target(19)
                    return lan.send(cipher.seal("target",["epoch":19,"id":1,"token":gate.token])!)
                }
                guard msg.n == 3, gate.epoch == 19 else { return false }
                ignoredDuplicate = true
                // Ping lets the probe see ordered progress without issuing another target.
                return lan.send(cipher.seal("ping")!)
            }
            if msg.t == "frame" {
                guard ignoredDuplicate, let id = msg.id, let epoch = msg.epoch, let frame = msg.frame else { return false }
                gate.render(id,epoch:epoch,frame:frame)
                guard gate.unlock(epoch:19,sent:true,recent:true) else { return false }
                let offer = gate.state(live:true,swipe:true,manualKeyboard:true)
                enabled = true
                return lan.send(cipher.seal("control",offer)!)
            }
            guard gate.ready, let epoch = msg.epoch, epoch == gate.epoch else { return false }
            if msg.t == "keyboard" {
                guard msg.tap == 0, let id = msg.id, let token = msg.token, let seq = msg.seq,
                      gate.acceptKeyboard(id:id,token:token,epoch:epoch,seq:seq) else { return false }
                if revoked && seq == 2 && msg.resumeFocus == 23 {
                    return lan.send(cipher.seal("blur",["epoch":gate.epoch,"tap":0,"keyboard":seq,"focus":0])!)
                }
                guard !granted, seq == 1 else { return false }
                granted = true
                return lan.send(cipher.seal("focus",["epoch":gate.epoch,"tap":0,"keyboard":seq,"focus":23,
                                                     "rect":[500,500,8000,1500],"multiline":false])!)
            }
            guard granted, !revoked, msg.focus == 23 else { return false }
            if msg.t == "blur" {
                guard edited, msg.tap == 0, msg.keyboard == .request(1) else { return false }
                revoked = true
                return lan.send(cipher.seal("blur",["epoch":gate.epoch,"tap":0,"keyboard":1,"focus":23])!)
            }
            if edited && msg.t == "edit" && msg.seq == 2 && msg.op == "shortcut" && msg.text == "location" {
                return lan.send(cipher.seal("edited",["epoch":gate.epoch,"focus":23,"ok":true,"seq":2])!)
            }
            guard msg.t == "edit", msg.seq == 1, msg.keyboard == nil,
                  msg.text == "北京🇨🇳", msg.op == "insert" else { return false }
            edited = true
            return lan.send(cipher.seal("edited",["epoch":gate.epoch,"focus":23,"ok":true,"seq":1])!)
        },ended:{})
        let pair = "TL1|127.0.0.1|\(udp.local.port)|\(key)\n"
        let java = Process()
        java.executableURL = URL(fileURLWithPath:CommandLine.arguments[1])
        java.arguments = ["-ea","-cp",CommandLine.arguments[2],"dev.leo.touchlab.ProductProbe"]
        let pipe = Pipe()
        java.standardInput = pipe
        try await Task.sleep(nanoseconds:150_000_000)
        try java.run()
        try pipe.fileHandleForWriting.write(contentsOf:Data(pair.utf8))
        try pipe.fileHandleForWriting.close()
        for _ in 0..<500 {
            try await Task.sleep(nanoseconds:20_000_000)
            if !java.isRunning { break }
        }
        if java.isRunning { java.terminate(); throw LabFailure("TLP1 timeout") }
        guard java.terminationStatus == 0, revoked, expectedSwipes.isEmpty, ignoredDuplicate, enabled, gap.tapped else {
            throw LabFailure("TLP1 mismatch")
        }
        lan.stop()
        udp.stop()
        print("TLP1 Swift ↔ Java · LAN 有序流、中文与 emoji、独立三指 UDP、忽略过期恢复请求通过")
        print("TLP1 Swift ↔ Java · 手动键盘请求、授权、输入、主动撤销和再次请求拒绝通过")
        print("TLP1 Swift ↔ Java · 762 ms 控制丢包后同代恢复、首个新点按通过")
        print("TLP1 Swift ↔ Java · 首帧放行、横滑与上下滑的轴向、进度及屏幕代次通过")
    }
}
