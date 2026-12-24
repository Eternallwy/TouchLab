import Foundation
import CryptoKit

// One cipher per approved pair. The helper, relay and LAN transport only see
// sealed records. The two directions never share a key or sequence space.
struct ProductWire {
    struct Message: Decodable {
        let n: UInt64
        let t: String
        let epoch, token, id, frame, tap, focus, seq: UInt32?
        let text, op: String?
        let speed: Bool?
    }
    private let outgoing: SymmetricKey
    private let incoming: SymmetricKey
    private var received: UInt64 = 0
    private var sent: UInt64 = 0

    init(secret: SymmetricKey, client: UInt64, host: Bool = true) {
        func key(_ role: String) -> SymmetricKey {
            var data = Data(("TLP1/"+role).utf8)
            withUnsafeBytes(of:client.bigEndian) { data.append(contentsOf:$0) }
            return SymmetricKey(data:Data(HMAC<SHA256>.authenticationCode(for:data,using:secret)))
        }
        outgoing = key(host ? "mac" : "pad")
        incoming = key(host ? "pad" : "mac")
    }

    mutating func seal(_ type: String, _ fields: [String:Any] = [:]) -> Data? {
        var body = fields
        body["t"] = type
        body["n"] = sent + 1
        guard JSONSerialization.isValidJSONObject(body),
              let bytes = try? JSONSerialization.data(withJSONObject:body,options:[.withoutEscapingSlashes]),
              bytes.count <= 8192-28,
              let record = try? AES.GCM.seal(bytes,using:outgoing).combined else { return nil }
        sent += 1
        return record
    }

    mutating func open(_ bytes: Data) -> Message? {
        guard (28...8192).contains(bytes.count),
              let box = try? AES.GCM.SealedBox(combined:bytes),
              let plain = try? AES.GCM.open(box,using:incoming),
              let value = try? JSONDecoder().decode(Message.self,from:plain),
              value.n == received+1,
              [value.epoch,value.token,value.id,value.frame,value.tap,value.focus,value.seq]
                  .allSatisfy({ ($0 ?? 0) <= UInt32(Int32.max) }) else { return nil }
        received = value.n
        return value
    }
}

// Only a rendered, actually transmitted frame may unlock one generation.
// An ordered record cannot extend the independent gesture acknowledgement lease.
struct ProductGate {
    private(set) var request: UInt32 = 0
    private(set) var token: UInt32 = 0
    private(set) var epoch: UInt32 = 0
    private(set) var frame: UInt32?
    private(set) var ready = false

    mutating func invalidate() {
        epoch = 0
        frame = nil
        ready = false
    }
    mutating func select(_ next: UInt32, token: UInt32) -> Bool {
        guard next > request, token > 0 else { return false }
        invalidate()
        request = next
        self.token = token
        return true
    }
    mutating func target(_ value: UInt32) {
        invalidate()
        epoch = value
    }
    mutating func render(_ id: UInt32, epoch value: UInt32, frame number: UInt32) {
        guard !ready, request != 0, id == request, value > 0, value == epoch, number > 0 else { return }
        frame = number
    }
    mutating func unlock(epoch value: UInt32, sent: Bool, recent: Bool) -> Bool {
        guard !ready, frame != nil, value == epoch, sent, recent else { return false }
        ready = true
        return true
    }
}
