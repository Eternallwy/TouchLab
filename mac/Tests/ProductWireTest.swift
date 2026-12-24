import Foundation
import CryptoKit

@main
struct ProductWireTest {
    static func main() throws {
        let secret = SymmetricKey(size:.bits128)
        var mac = ProductWire(secret:secret,client:7)
        var pad = ProductWire(secret:secret,client:7,host:false)
        var stranger = ProductWire(secret:secret,client:9)
        let first = pad.seal("hi")!
        let second = pad.seal("edit",["text":"北京👋","epoch":4,"seq":1,"focus":6])!
        precondition(mac.open(second) == nil)
        precondition(mac.open(Data(first.dropLast())) == nil)
        precondition(stranger.open(first) == nil && pad.open(first) == nil)
        precondition(mac.open(first)?.t == "hi" && mac.open(first) == nil)
        precondition(mac.open(second)?.text == "北京👋")
        precondition(mac.seal("edit",["text":String(repeating:"界",count:4096)]) == nil)
        let response = mac.seal("control",["id":2,"epoch":4,"live":true])!
        precondition(pad.open(response)?.epoch == 4)
        var gate = ProductGate()
        precondition(gate.select(1,token:2))
        gate.target(2)
        gate.render(1,epoch:1,frame:4)
        precondition(!gate.unlock(epoch:2,sent:true,recent:true))
        gate.render(1,epoch:2,frame:4)
        precondition(!gate.unlock(epoch:2,sent:false,recent:true))
        precondition(!gate.unlock(epoch:2,sent:true,recent:false))
        precondition(gate.unlock(epoch:2,sent:true,recent:true))
        precondition(allowsPadVerification(connected:[8,9],approved:[9,8],separateSpaces:true))
        for ids: [UInt32] in [[],[8],[8,8],[8,10],[8,9,10]] {
            precondition(!allowsPadVerification(connected:[8,9],approved:ids,separateSpaces:true))
        }
        precondition(!allowsPadVerification(connected:[8,9],approved:[9,8],separateSpaces:false))
        precondition(!allowsPadVerification(connected:[8],approved:[8],separateSpaces:true))
        let request = pad.seal("verify",["id":1,"token":2,"epoch":2])!
        let verification = mac.open(request)!
        precondition(gate.matchesVerification(verification))
        for fields in [["id":2,"token":2,"epoch":2],["id":1,"token":3,"epoch":2],
                       ["id":1,"token":2,"epoch":1],["id":1,"epoch":2]] {
            let stale = mac.open(pad.seal("verify",fields)!)!
            precondition(!gate.matchesVerification(stale))
        }
        for (live,swipe,checking,held,allowed) in [(true,false,false,false,true),
                (false,false,false,false,false),(true,true,false,false,false),
                (true,false,true,false,false),(true,false,false,true,false)] {
            let state = gate.state(live:live,swipe:swipe,checking:checking,held:held,verify:true)
            let capability = pad.open(mac.seal("control",state)!)!
            precondition((capability.verify == true) == allowed)
        }
        precondition(!gate.select(1,token:3) && gate.token == 2)
        precondition(gate.select(2,token:3) && !gate.ready)
        precondition(!gate.matchesVerification(verification))
        precondition(gate.state(live:true,swipe:false,checking:false,verify:true)["verify"] == nil)
        print("PASS   三指验证仅在全屏授权、独立空间与当前放行代次有效")
        gate.target(3)
        gate.render(1,epoch:3,frame:4)
        precondition(!gate.unlock(epoch:3,sent:true,recent:true))
        gate.render(2,epoch:3,frame:4)
        precondition(gate.acceptsResume(id:2,epoch:3))
        precondition(!gate.acceptsResume(id:1,epoch:3))
        precondition(!gate.acceptsResume(id:2,epoch:2))
        precondition(!gate.acceptsResume(id:nil,epoch:3))
        precondition(!gate.acceptsResume(id:2,epoch:nil))
        gate.invalidate()
        precondition(!gate.unlock(epoch:3,sent:true,recent:true))
        precondition(!gate.acceptsResume(id:2,epoch:3))
        precondition(!gate.acceptsResume(id:2,epoch:0))
        precondition(gate.acceptsResume(id:nil,epoch:nil))
        gate.target(4)
        precondition(!gate.acceptsResume(id:2,epoch:3))
        precondition(gate.acceptsResume(id:2,epoch:4))
        for held: Bool? in [nil,true,false,nil] {
            let fields = gate.state(live:true,swipe:false,checking:held == nil,held:held)
            precondition(fields["live"] as? Bool == true && fields["swipe"] as? Bool == false)
            precondition(fields["checking"] as? Bool == (held == nil))
            let record = mac.seal("control",fields)!
            let update = pad.open(record)!
            precondition(update.t == "control" && update.id == 2 && update.token == 3 && update.epoch == 4)
            precondition(update.held == held)
        }
        testControlHold()
        for kind in [LivePacket.Kind.active,.end,.cancel] {
            let p = LivePacket(kind:kind,axis:1,client:7,seq:5,ack:2,stroke:1,position:80000,swipeEpoch:4)
            let encoded = try p.encrypted(secret)
            precondition(encoded.count == 88 && LivePacket.fromClient(encoded,key:secret) == p)
        }
        for kind in [LivePacket.Kind.hello,.idle,.bye] {
            let p = LivePacket(kind:kind,client:7,seq:5,swipeEpoch:4)
            let encoded = try p.encrypted(secret)
            precondition(LivePacket.fromClient(encoded,key:secret) == nil)
        }
        print("TLP1 · 会话隔离、动作次序、首帧放行、三指目标代次通过")
    }

    private static func testControlHold() {
        var lease = ProductControlLease()
        var order = LiveInputOrder()
        var stroke = LiveStroke()
        var cancels = 0
        let sink: LiveStroke.Sink = { step,_,_ in
            if step == .cancel { cancels += 1 }
            return true
        }
        var swipe = LivePacket(kind:.active,axis:1,client:7,seq:2,ack:1,stroke:1,position:30000,swipeEpoch:4)
        precondition(lease.accept(at:1,sentAt:0.9,idle:false,sameDisplay:true) == .fresh)
        precondition(order.admit(swipe,live:true) && stroke.handle(swipe,at:1,sink:sink) == .echo)
        precondition(!lease.holdIfNeeded(at:1.449,videoFresh:true))
        precondition(lease.holdIfNeeded(at:1.45,videoFresh:true))
        stroke.cancel(sink)
        precondition(!lease.holdIfNeeded(at:1.46,videoFresh:true) && cancels == 1)
        // A recent pre-hold reply, an action, and a different display cannot restore control.
        precondition(lease.accept(at:1.5,sentAt:1.44,idle:true,sameDisplay:true) == .rejected)
        precondition(lease.accept(at:1.5,sentAt:1.45,idle:true,sameDisplay:true) == .rejected)
        precondition(lease.accept(at:1.5,sentAt:1.46,idle:false,sameDisplay:true) == .rejected)
        precondition(lease.accept(at:1.5,sentAt:1.46,idle:true,sameDisplay:false) == .rejected)
        precondition(lease.accept(at:2,sentAt:1.54,idle:true,sameDisplay:true) == .rejected)
        precondition(lease.held && !lease.fresh(at:2))
        precondition(lease.accept(at:2,sentAt:1.9,idle:true,sameDisplay:true) == .restored)
        precondition(lease.accept(at:2.01,sentAt:1.91,idle:true,sameDisplay:true) == .fresh)
        precondition(!lease.held && lease.fresh(at:2.01))
        precondition(stroke.handle(swipe,at:2.01,sink:sink) == .aborted)
        // An unseen stroke refused during the outage stays retired in both recognizers.
        order.retire(2)
        swipe.stroke = 2
        precondition(!order.admit(swipe,live:true))
        let tap = LivePacket(kind:.pointerEnd,client:7,seq:3,stroke:2,
            pointer:PointerPayload(action:.tap,epoch:4,x:1,y:1,u:0,v:0))
        precondition(!order.admit(tap,live:true))
        swipe.stroke = 3
        precondition(order.admit(swipe,live:true) && stroke.handle(swipe,at:2.02,sink:sink) == .echo)
        precondition(lease.holdIfNeeded(at:2.05,videoFresh:false))
        precondition(!lease.holdIfNeeded(at:2.06,videoFresh:false))
        precondition(lease.accept(at:2.07,sentAt:2.06,idle:true,sameDisplay:false) == .rejected)
        precondition(lease.accept(at:2.08,sentAt:2.06,idle:true,sameDisplay:true) == .restored)
        precondition(lease.holdIfNeeded(at:2.09,videoFresh:false))
        lease.retire(at:2.1)
        precondition(!lease.held && !lease.fresh(at:2.1))
        precondition(lease.accept(at:2.2,sentAt:2.09,idle:true,sameDisplay:true) == .rejected)
        precondition(lease.accept(at:2.2,sentAt:2.11,idle:true,sameDisplay:true) == .fresh)
        print("PASS   450 毫秒停控、仅新回执恢复、拒绝旧手势与迟到的换代请求")
    }
}
