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
        precondition(!gate.select(1,token:3) && gate.token == 2)
        precondition(gate.select(2,token:3) && !gate.ready)
        gate.target(3)
        gate.render(1,epoch:3,frame:4)
        precondition(!gate.unlock(epoch:3,sent:true,recent:true))
        gate.render(2,epoch:3,frame:4)
        gate.invalidate()
        precondition(!gate.unlock(epoch:3,sent:true,recent:true))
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
}
