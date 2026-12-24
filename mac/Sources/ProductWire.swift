import Foundation
import CryptoKit

// One cipher per approved pair. The helper, relay and LAN transport only see
// sealed records. The two directions never share a key or sequence space.
struct ProductWire {
    // control advertises a capability. focus/blur identify a particular request.
    enum Keyboard: Decodable, Equatable {
        case capability(Bool), request(UInt32)

        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            if let flag = try? field.decode(Bool.self) { self = .capability(flag); return }
            let id = try field.decode(UInt32.self)
            guard id > 0, id <= UInt32(Int32.max) else {
                throw DecodingError.dataCorruptedError(in:field,debugDescription:"Invalid keyboard request")
            }
            self = .request(id)
        }
    }

    struct Message: Decodable {
        let n: UInt64
        let t: String
        let epoch, token, id, frame, tap, focus, seq, resumeFocus: UInt32?
        let text, op: String?
        let speed, held, manualKeyboard, shortcuts: Bool?
        let keyboard: Keyboard?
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
              [value.epoch,value.token,value.id,value.frame,value.tap,value.focus,value.seq,value.resumeFocus]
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
    private var lastKeyboard: UInt32 = 0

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
    // Foreground resume is unconditional. An automatic repair may only
    // replace the exact target that was still visible when it was requested.
    func acceptsResume(id: UInt32?, epoch value: UInt32?) -> Bool {
        if id == nil && value == nil { return true }
        guard let id, let value, id > 0, value > 0 else { return false }
        return id == request && value == epoch
    }
    func state(live: Bool, swipe: Bool, held: Bool? = nil, manualKeyboard: Bool = false) -> [String:Any] {
        var fields: [String:Any] = ["id":request,"token":token,"epoch":epoch,
                                    "live":live,"swipe":swipe && live,"checking":false]
        if let held { fields["held"] = held }
        if live && ready {
            fields["keyboard"] = true
            if manualKeyboard {
                fields["manualKeyboard"] = true
                fields["shortcuts"] = true
            }
        }
        return fields
    }
    // The request sequence belongs to the session and survives screen changes.
    mutating func acceptKeyboard(id: UInt32, token: UInt32, epoch: UInt32, seq: UInt32) -> Bool {
        guard ready, id == request, token == self.token, epoch == self.epoch,
              seq > lastKeyboard, seq <= UInt32(Int32.max) else { return false }
        lastKeyboard = seq
        return true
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

// The ordered keyboard request can beat the UDP mouse-up. Only a click
// already posted to macOS may release it, never a timeout or a later click.
struct KeyboardOrder {
    enum Decision: Equatable { case open, wait, reject }
    private(set) var lastTap: UInt32 = 0
    private(set) var waiting: (seq: UInt32,tap: UInt32,until: TimeInterval)?

    mutating func request(seq: UInt32, tap: UInt32, now: TimeInterval) -> Decision {
        waiting = nil
        if tap == lastTap { return .open }
        guard tap > lastTap else { return .reject }
        waiting = (seq,tap,now+0.45)
        return .wait
    }

    mutating func posted(_ tap: UInt32, now: TimeInterval) -> (seq: UInt32, open: Bool)? {
        guard tap > lastTap else { return nil }
        lastTap = tap
        guard let w = waiting, tap >= w.tap else { return nil }
        waiting = nil
        return (w.seq,tap == w.tap && now < w.until)
    }

    @discardableResult mutating func cancel(_ seq: UInt32? = nil) -> Bool {
        guard let w = waiting, seq == nil || seq == w.seq else { return false }
        waiting = nil
        return true
    }
}

// A brief control outage does not retire a rendered target. Require an
// IDLE acknowledging a Mac reply sent after the interruption before reuse.
// Both timestamps come from the host's monotonic clock.
struct ProductControlLease {
    enum Receipt { case rejected, fresh, restored }
    private var after: TimeInterval = 0
    private var until: TimeInterval = 0
    private(set) var held = false

    func fresh(at t: TimeInterval) -> Bool { t < until }

    mutating func retire(at t: TimeInterval) {
        after = t
        until = 0
        held = false
    }

    mutating func holdIfNeeded(at t: TimeInterval, videoFresh: Bool) -> Bool {
        guard !held, !fresh(at:t) || !videoFresh else { return false }
        retire(at:t)
        held = true
        return true
    }

    mutating func accept(at t: TimeInterval, sentAt: TimeInterval, idle: Bool, sameDisplay: Bool) -> Receipt {
        guard sentAt > after, sentAt <= t, t-sentAt <= LivePacket.inputLifetime else { return .rejected }
        let restoring = held
        if restoring && !(idle && sameDisplay) { return .rejected }
        held = false
        until = t + LivePacket.inputLifetime
        return restoring ? .restored : .fresh
    }
}
