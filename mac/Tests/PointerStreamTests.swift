import Foundation
import CryptoKit

@MainActor
enum PointerStreamTests {
    private static func swipeRecovery(_ key: SymmetricKey) throws {
        let tag: UInt64 = 0x544c5201_00000000
        var hello = LivePacket(kind:.hello,client:1,seq:42,ack:tag|7,position:2)
        let bytes = try hello.encrypted(key)
        precondition(bytes.count == 68 && LivePacket.fromClient(bytes,key:key)?.recoveryStroke == 7)
        for invalid: UInt64 in [0,7,tag,tag|0x80000000,tag|0xffffffff,0x544c5202_00000007] {
            hello.ack = invalid
            precondition(hello.recoveryStroke == nil)
        }
        for kind: LivePacket.Kind in [.readyFinished,.readySealed] {
            let response = LivePacket(kind:kind,axis:2,live:true,client:1,seq:3,ack:42,stroke:7,position:65535)
            let data = try response.encrypted(key)
            precondition(kind.isReady && data.count == 68 && LivePacket.fromClient(data,key:key) == nil)
        }
        var order = LiveInputOrder()
        var swipe = LiveStroke()
        var commits = 0
        let sink: LiveStroke.Sink = { phase,_,_ in
            if phase == .end { commits += 1 }
            return true
        }
        for id: UInt32 in 1...300 {
            let active = LivePacket(kind:.active,axis:1,client:1,seq:3,stroke:id,position:75000)
            let end = LivePacket(kind:.end,axis:1,client:1,seq:4,stroke:id,position:75000)
            let cancel = LivePacket(kind:.cancel,axis:1,client:1,seq:5,stroke:id,position:75000)
            let other = LivePacket(kind:.pointerEnd,axis:1,client:1,seq:6,stroke:id,
                                   pointer:PointerPayload(action:.tap,epoch:1,x:0,y:0,u:0,v:0))
            let t = TimeInterval(id)
            let sample = id%6
            if sample != 0 {
                precondition(order.admit(active,live:true))
                precondition(swipe.handle(active,at:t,sink:sink) == .echo)
            }
            switch sample {
            case 1: // Commit succeeded, all terminal receipts were lost.
                precondition(swipe.handle(end,at:t+0.1,sink:sink) == .finished)
                precondition(swipe.handle(end,at:t+0.2,sink:sink) == .finished)
            case 2: // A cancel also replies FINISHED, but is not a committed END.
                precondition(swipe.handle(cancel,at:t+0.1,sink:sink) == .finished)
                precondition(swipe.handle(end,at:t+0.2,sink:sink) == .aborted)
            case 3:
                precondition(swipe.expire(t+0.7,sink))
                precondition(swipe.handle(end,at:t+0.71,sink:sink) == .aborted)
            case 4:
                precondition(swipe.handle(end,at:t+0.1,sink:{ phase,_,_ in phase != .end }) == .aborted)
            default: break // Entire stroke lost, or HELLO reached us before the END.
            }
            swipe.cancel(sink)
            let result: LivePacket.Kind = sample == 1 ? .readyFinished : .readySealed
            for _ in 0..<2 { precondition(order.seal(id,live:true,stroke:swipe) == result) }
            precondition(!order.admit(active,live:true) && !order.admit(end,live:true))
            precondition(!order.admit(other,live:true))
            precondition(order.seal(id,live:false,stroke:swipe) == .ready)
            if id > 1 { precondition(order.seal(id-1,live:true,stroke:swipe) == .ready) }
            order.modeChanged()
            precondition(order.seal(id,live:true,stroke:swipe) == .ready)
        }
        precondition(commits == 50)
        let pointer = LivePacket(kind:.pointerActive,axis:2,client:1,seq:7,stroke:301,
                                 pointer:PointerPayload(action:.move,epoch:1,x:0,y:0,u:0,v:0))
        precondition(order.admit(pointer,live:true))
        precondition(order.seal(301,live:true,stroke:swipe) == .ready && !order.admit(pointer,live:true))
        print("PASS   三指恢复查询 300 轮，完成、取消、超时、先查询后到达、指针及模式隔离")
    }

    static func run() throws {
        let screen = CGRect(x:-2000,y:-180,width:2000,height:1200)
        let key = SymmetricKey(size:.bits128)
        try swipeRecovery(key)
        func sample(_ action: PointerPayload.Action, _ u: Int32, _ v: Int32, epoch: UInt32 = 17) -> PointerPayload {
            PointerPayload(action:action,epoch:epoch,x:50_000,y:25_000,u:u,v:v)
        }
        func packet(_ id: UInt32, _ phase: LivePacket.Kind, _ value: PointerPayload) -> LivePacket {
            LivePacket(kind:phase,axis:value.action.rawValue,client:1,seq:2,ack:1,stroke:id,pointer:value)
        }
        func decode(_ p: LivePacket) throws -> LivePacket? {
            LivePacket.fromClient(try p.encrypted(key),key:key)
        }
        let tap = packet(1,.pointerEnd,sample(.tap,50_000,25_000))
        var callbacks = 0
        // Mock sink only, no native event construction or posting.
        let probes = PointerStream { _,_ in }
        probes.onTap = { epoch,id,p in
            precondition(epoch == 17 && id == 1 && p == CGPoint(x:-1000,y:120))
            callbacks += 1
        }
        var direct = tap
        direct.live = true
        for _ in 0..<5 { _ = try probes.handle(direct,bounds:screen,live:true,at:0) }
        probes.reset()
        _ = try probes.handle(tap,bounds:screen,live:false,at:1)
        precondition(callbacks == 1)
        let idle = LivePacket(kind:.idle,client:1,seq:2,ack:1)
        precondition(idle.checkAck(age:0.45,mesh:false) == .fresh)
        precondition(idle.checkAck(age:0.451,mesh:false) == .expired)
        precondition(idle.checkAck(age:0.451,mesh:true) == .heartbeat)
        precondition(idle.checkAck(age:2.4,mesh:true) == .heartbeat)
        precondition(idle.checkAck(age:2.401,mesh:true) == .expired)
        for kind: LivePacket.Kind in [.active,.end,.cancel,.pointerActive,.pointerEnd,.pointerCancel] {
            let input = LivePacket(kind:kind,axis:1,client:1,seq:2,ack:1,stroke:1)
            precondition(input.checkAck(age:0.45,mesh:true) == .fresh)
            precondition(input.checkAck(age:0.451,mesh:true) == .expired)
        }
        for invalid in [LivePacket(kind:.idle,live:true,client:1,seq:2),
                        LivePacket(kind:.idle,client:1,seq:2,stroke:1),
                        LivePacket(kind:.idle,client:1,seq:2,pointer:tap.pointer),
                        LivePacket(kind:.idle,client:1,seq:2,position:1)] {
            precondition(invalid.checkAck(age:1,mesh:true) == .expired)
        }
        print("PASS   仅私网无输入心跳允许 2.4 秒回执，所有实际输入仍限制 450 毫秒")
        var altered = try tap.encrypted(key)
        precondition(altered.count == 88 && LivePacket.fromClient(altered,key:key) == tap)
        altered[20] ^= 1
        precondition(LivePacket.fromClient(altered,key:key) == nil)
        var missing = tap
        missing.pointer = nil
        for invalid in [missing,packet(1,.pointerActive,tap.pointer!),packet(1,.active,tap.pointer!),
                        packet(1,.pointerActive,sample(.move,100_001,2)),
                        packet(1,.pointerActive,sample(.drag,1,0,epoch:0)),
                        packet(1,.pointerActive,sample(.scroll,0,Int32.min)),
                        packet(1,.pointerActive,sample(.pinch,0,0)),
                        packet(1,.pointerActive,sample(.pinch,800_001,0))] {
            let parsed = try decode(invalid)
            precondition(parsed == nil)
        }
        print("PASS   触控分包长度、认证、动作类型、坐标与缩放边界")

        var events = [PointerStep]()
        var failDrag = false
        let stream = PointerStream { step, live in
            precondition(!live)
            if failDrag && step.action == .drag { throw PointerDriver.Failure.pointer }
            events.append(step)
        }
        func expect(_ p: LivePacket,_ kind: LivePacket.Kind,_ t: Double, bounds: CGRect? = nil) throws {
            let result = try stream.handle(p,bounds:p.pointer?.epoch == 17 ? bounds ?? screen : nil,live:false,at:t)
            precondition(result == kind)
        }
        try expect(tap,.finished,0)
        try expect(tap,.finished,0.1)
        try expect(packet(2,.pointerEnd,sample(.tap,50_000,25_000,epoch:16)),.aborted,0.2)
        var wrong = packet(3,.pointerEnd,tap.pointer!)
        wrong.live = true
        try expect(wrong,.aborted,0.3)
        let drag = sample(.drag,100_000,100_000)
        try expect(packet(4,.pointerEnd,drag),.aborted,0.4)
        try expect(packet(4,.pointerActive,drag),.aborted,0.5)
        precondition(events.count == 1 && events[0].action == .click && events[0].point == CGPoint(x:-1000,y:120))
        try expect(packet(5,.pointerActive,drag),.echo,1)
        try expect(tap,.aborted,1.1)
        precondition(stream.running && !stream.expire(1.34) && stream.expire(1.36))
        try expect(packet(5,.pointerActive,drag),.aborted,1.37)
        precondition(events.suffix(3).map(\.action) == [.down,.drag,.up])
        precondition(events.last?.phase == .cancel && events.last?.point == CGPoint(x:-1,y:1019))
        try expect(packet(6,.pointerActive,drag),.echo,2)
        try expect(packet(6,.pointerActive,drag),.aborted,2.1,bounds:screen.offsetBy(dx:1,dy:0))
        try expect(packet(7,.pointerActive,drag),.echo,3)
        try expect(packet(7,.pointerCancel,sample(.drag,0,0)),.finished,3.1)
        precondition(events.last?.point == CGPoint(x:-1,y:1019) && !stream.running)
        failDrag = true
        do {
            try expect(packet(8,.pointerActive,drag),.echo,4)
            fatalError("Missing failure")
        } catch PointerDriver.Failure.pointer {}
        precondition(!stream.running && events.last?.action == .up && events.last?.phase == .cancel)
        precondition(events.filter{$0.action == .down}.count == events.filter{$0.action == .up}.count)
        print("PASS   点击去重、过期屏幕与模式、迟到松手、拖动超时、布局变化及异常释放")

        events.removeAll()
        try expect(packet(9,.pointerActive,sample(.scroll,0,8_000)),.echo,5)
        try expect(packet(9,.pointerActive,sample(.scroll,0,8_000)),.echo,5.1)
        try expect(packet(9,.pointerEnd,sample(.scroll,3_000,-4_000)),.finished,5.2)
        precondition(events.map(\.phase) == [.begin,.change,.change,.end])
        precondition(events.reduce(0){$0+$1.dx} == 60 && events.reduce(0){$0+$1.dy} == -48)
        events.removeAll()
        try expect(packet(10,.pointerActive,sample(.pinch,12_500,0)),.echo,6)
        try expect(packet(10,.pointerActive,sample(.pinch,800_000,0)),.echo,6.1)
        try expect(packet(10,.pointerEnd,sample(.pinch,25_000,0)),.finished,6.2)
        precondition(events.allSatisfy { (-0.5...1).contains($0.dx) && $0.point == CGPoint(x:-1000,y:120) })
        precondition(events.reduce(1){$0*(1+$1.dx)} == 0.25 && !stream.running)
        print("PASS   滚动反向与重复位置、捏合大跨度丢包恢复与固定中心")

        failDrag = false
        events.removeAll()
        // A stationary finger sends repeated coordinates. The mouse remains
        // held without another press, then moves and releases only once.
        for i in 0...128 { try expect(packet(11,.pointerActive,drag),.echo,7+Double(i)/4) }
        let moved = sample(.drag,70_000,10_000)
        try expect(packet(11,.pointerActive,moved),.echo,39.1)
        try expect(packet(11,.pointerEnd,moved),.finished,39.2)
        try expect(packet(11,.pointerEnd,moved),.finished,39.3)
        precondition(events.map(\.action) == [.down,.drag,.drag,.up] && events.last?.phase == .end)
        events.removeAll()
        for i in 0...128 { try expect(packet(12,.pointerActive,drag),.echo,40+Double(i)/4) }
        precondition(!stream.expire(72.34) && stream.expire(72.36))
        try expect(packet(12,.pointerActive,moved),.aborted,72.37)
        try expect(packet(12,.pointerEnd,moved),.aborted,72.38)
        precondition(events.map(\.action) == [.down,.drag,.up] && events.last?.phase == .cancel)
        let scroll = packet(13,.pointerActive,sample(.scroll,0,8_000))
        for i in 0..<120 { try expect(scroll,.echo,73+Double(i)/4) }
        try expect(scroll,.aborted,103)
        precondition(!stream.running && events.last?.action == .scroll && events.last?.phase == .cancel)
        print("PASS   拖动保持 32 秒再移动松手，失联 350 毫秒仍释放，双指滚动保留 30 秒上限")
    }
}
