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
        precondition(gate.state(live:true,swipe:true)["keyboard"] == nil)
        precondition(!gate.acceptKeyboard(id:1,token:2,epoch:2,seq:1))
        gate.render(1,epoch:1,frame:4)
        precondition(!gate.unlock(epoch:2,sent:true,recent:true))
        gate.render(1,epoch:2,frame:4)
        precondition(!gate.unlock(epoch:2,sent:false,recent:true))
        precondition(!gate.unlock(epoch:2,sent:true,recent:false))
        precondition(gate.unlock(epoch:2,sent:true,recent:true))
        let released = gate.state(live:true,swipe:true)
        precondition(released["manualKeyboard"] == nil && released["shortcuts"] == nil)
        let manual = gate.state(live:true,swipe:true,manualKeyboard:true)
        precondition(pad.open(mac.seal("control",manual)!)?.shortcuts == true)
        precondition(gate.state(live:false,swipe:true,manualKeyboard:true)["shortcuts"] == nil)
        let resume = pad.seal("keyboard",["tap":7,"seq":2,"resumeFocus":5])!
        precondition(mac.open(resume)?.resumeFocus == 5 && mac.open(resume) == nil)
        precondition(gate.state(live:true,swipe:true,manualKeyboard:true)["manualKeyboard"] as? Bool == true)
        precondition(gate.state(live:false,swipe:true,manualKeyboard:true)["manualKeyboard"] == nil)
        precondition(pad.open(mac.seal("control",released)!)?.keyboard == .capability(true))
        precondition(gate.state(live:false,swipe:true)["keyboard"] == nil)
        precondition(!gate.acceptKeyboard(id:2,token:2,epoch:2,seq:1))
        precondition(!gate.acceptKeyboard(id:1,token:3,epoch:2,seq:1))
        precondition(!gate.acceptKeyboard(id:1,token:2,epoch:3,seq:1))
        precondition(gate.acceptKeyboard(id:1,token:2,epoch:2,seq:1))
        precondition(!gate.acceptKeyboard(id:1,token:2,epoch:2,seq:1))
        let cancelled = pad.seal("blur",["epoch":2,"tap":0,"focus":0,"keyboard":1])!
        precondition(mac.open(cancelled)?.keyboard == .request(1))
        precondition(released["swipe"] as? Bool == true && released["checking"] as? Bool == false)
        precondition(released["verify"] == nil && gate.state(live:false,swipe:true)["swipe"] as? Bool == false)
        precondition(!gate.select(1,token:3) && gate.token == 2)
        precondition(gate.select(2,token:3) && !gate.ready)
        gate.target(3)
        gate.render(1,epoch:3,frame:4)
        precondition(!gate.unlock(epoch:3,sent:true,recent:true))
        gate.render(2,epoch:3,frame:4)
        precondition(gate.unlock(epoch:3,sent:true,recent:true))
        precondition(!gate.acceptKeyboard(id:2,token:3,epoch:3,seq:1))
        precondition(gate.acceptKeyboard(id:2,token:3,epoch:3,seq:2))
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
            let fields = gate.state(live:true,swipe:false,held:held)
            precondition(fields["live"] as? Bool == true && fields["swipe"] as? Bool == false)
            precondition(fields["checking"] as? Bool == false)
            let record = mac.seal("control",fields)!
            let update = pad.open(record)!
            precondition(update.t == "control" && update.id == 2 && update.token == 3 && update.epoch == 4)
            precondition(update.held == held)
        }
        var order = KeyboardOrder()
        precondition(order.request(seq:1,tap:0,now:1) == .open)
        precondition(order.request(seq:2,tap:4,now:1) == .wait)
        precondition(order.posted(3,now:1.1) == nil && !order.cancel(1))
        let allowed = order.posted(4,now:1.2)
        precondition(allowed?.open == true && allowed?.seq == 2)
        precondition(order.request(seq:3,tap:3,now:2) == .reject)
        precondition(order.request(seq:4,tap:4,now:2) == .open)
        precondition(order.request(seq:5,tap:5,now:3) == .wait)
        precondition(order.posted(5,now:3.5)?.open == false)
        precondition(order.request(seq:6,tap:6,now:4) == .wait)
        precondition(order.cancel(6) && order.posted(6,now:4.1) == nil)
        precondition(order.request(seq:7,tap:7,now:5) == .wait)
        precondition(order.posted(8,now:5.1)?.open == false && order.waiting == nil)
        print("PASS   手动键盘等待对应点按，拒绝错序、超时和已取消请求")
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
