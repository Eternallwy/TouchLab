import Foundation
import CryptoKit

// TLG1 messages always fit a single small UDP datagram. CryptoKit combined
// format: 12-byte fresh nonce | 40 or 60 encrypted bytes | 16-byte tag.
struct LivePacket: Equatable {
    enum Kind: UInt8 {
        case hello = 1, idle, active, end, cancel, bye
        case pointerActive, pointerEnd, pointerCancel
        case waiting = 11, ready, echo, finished, closed, aborted
        case readyFinished = 17, readySealed = 18

        var isReady: Bool { self == .ready || self == .readyFinished || self == .readySealed }
    }
    let kind: Kind
    var axis: UInt8 = 0
    var live: Bool = false
    let client: UInt64
    let seq: UInt64
    var ack: UInt64 = 0
    var stroke: UInt32 = 0
    var position: Int32 = 0
    var pointer: PointerPayload? = nil
    var swipeEpoch: UInt32? = nil
    var progress: Double { Double(position) / 100_000 }
    var vertical: Bool { axis == 2 }

    // HELLO has no input credential. Only a connected peer may ask for a
    // previous swipe's outcome in that slot. Legacy peers ignore HELLO.ack.
    var recoveryStroke: UInt32? {
        guard kind == .hello, ack >> 32 == 0x544c5201 else { return nil }
        let id = UInt32(truncatingIfNeeded:ack)
        return id > 0 && id <= UInt32(Int32.max) ? id : nil
    }

    // A delayed heartbeat may prove liveness, never grant control.
    static let inputLifetime: TimeInterval = 0.45
    enum Ack { case fresh, heartbeat, expired }
    func checkAck(age: TimeInterval, mesh: Bool) -> Ack {
        guard age >= 0 else { return .expired }
        if age <= Self.inputLifetime { return .fresh }
        guard mesh, age <= 2.4, kind == .idle, stroke == 0, !live,
              pointer == nil, position == 0, axis == 0 else { return .expired }
        return .heartbeat
    }

    func encrypted(_ key: SymmetricKey) throws -> Data {
        var data = Data([0x54,0x4c,0x47,0x31,kind.rawValue,axis,live ? 1 : 0,swipeEpoch == nil ? 0 : 1])
        func add<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.bigEndian) { data.append(contentsOf:$0) }
        }
        add(client); add(seq); add(ack); add(stroke); add(position)
        if let pointer {
            add(pointer.epoch); add(pointer.x); add(pointer.y); add(pointer.u); add(pointer.v)
        }
        if let swipeEpoch {
            add(swipeEpoch)
            data.append(Data(repeating:0,count:16))
        }
        guard let wrapped = try AES.GCM.seal(data,using:key).combined else {
            throw LabFailure("无法生成配对消息")
        }
        return wrapped
    }

    static func fromClient(_ bytes: Data, key: SymmetricKey) -> Self? {
        guard bytes.count == 68 || bytes.count == 88,
              let box = try? AES.GCM.SealedBox(combined:bytes),
              let plain = try? AES.GCM.open(box,using:key), plain.count == bytes.count-28 else { return nil }
        return plain.withUnsafeBytes { raw -> Self? in
            func read<T: FixedWidthInteger>(_ offset: Int) -> T {
                T(bigEndian:raw.loadUnaligned(fromByteOffset:offset,as:T.self))
            }
            guard read(0) as UInt32 == 0x544c4731, let kind = Kind(rawValue:raw[4]),
                  raw[6] <= 1, raw[7] <= 1 else { return nil }
            var value = Self(kind:kind,axis:raw[5],live:raw[6] == 1,client:read(8),seq:read(16),ack:read(24),
                             stroke:read(32),position:read(36))
            guard value.client > 0, value.seq > 0, value.seq <= UInt64(Int64.max),
                  value.stroke <= UInt32(Int32.max) else { return nil }
            if kind == .pointerActive || kind == .pointerEnd || kind == .pointerCancel {
                guard raw.count == 60, raw[7] == 0, value.stroke > 0, value.position == 0,
                      let action = PointerPayload.Action(rawValue:value.axis) else { return nil }
                let payload = PointerPayload(action:action,epoch:read(40),x:read(44),y:read(48),
                                             u:read(52),v:read(56))
                guard payload.valid, action != .tap || kind != .pointerActive else { return nil }
                value.pointer = payload
                return value
            }
            guard !value.live else { return nil }
            if raw[7] == 1 {
                guard raw.count == 60, [.active,.end,.cancel].contains(kind),
                      raw[44..<60].allSatisfy({ $0 == 0 }) else { return nil }
                let epoch: UInt32 = read(40)
                guard epoch > 0, epoch <= UInt32(Int32.max) else { return nil }
                value.swipeEpoch = epoch
            } else if raw.count != 40 { return nil }
            switch value.kind {
            case .hello:
                guard value.axis == 0, value.stroke == 0, (0...3).contains(value.position) else { return nil }
            case .idle, .bye:
                guard value.axis == 0, value.stroke == 0, value.position == 0 else { return nil }
            case .active, .end, .cancel:
                guard value.axis == 1 || value.axis == 2, value.stroke > 0,
                      (-100_000...100_000).contains(value.position) else { return nil }
            default: return nil
            }
            return value
        }
    }
}

// All packets carry their origin and absolute progress. Losing an update
// cannot accumulate drift, and no point is interpreted before authentication.
struct PointerPayload: Equatable {
    enum Action: UInt8 {
        case tap = 1, move, drag, scroll, pinch
        var title: String {
            switch self {
            case .tap: return "点按"
            case .move: return "移动指针"
            case .drag: return "长按拖动"
            case .scroll: return "双指滚动"
            case .pinch: return "应用缩放"
            }
        }
    }
    let action: Action
    let epoch: UInt32
    let x, y, u, v: Int32
    var valid: Bool {
        let unit: ClosedRange<Int32> = 0...100_000
        guard epoch > 0, epoch <= UInt32(Int32.max), unit.contains(x), unit.contains(y) else { return false }
        switch action {
        case .tap: return u == x && v == y
        case .move, .drag: return unit.contains(u) && unit.contains(v)
        case .scroll: return (-100_000...100_000).contains(u) && (-100_000...100_000).contains(v)
        case .pinch: return (12_500...800_000).contains(u) && v == 0
        }
    }
}

// A single monotone stroke space covers both recognizers. Even an END whose
// ACTIVE never arrived must be retired when we report that it was cancelled.
struct LiveInputOrder {
    private(set) var latest: UInt32 = 0
    private var pointer = false
    private var live: Bool?
    private var sealedThrough: UInt32 = 0

    mutating func modeChanged() { live = nil }

    // Never let a retry of input refused during a hold start a new stroke
    // in either recognizer, even if its next packet carries a fresh ACK.
    mutating func retire(_ id: UInt32) {
        sealedThrough = max(sealedThrough,id)
    }

    mutating func admit(_ p: LivePacket, live mode: Bool) -> Bool {
        guard p.stroke > sealedThrough, p.stroke >= latest else { return false }
        if p.stroke == latest { return pointer == (p.pointer != nil) }
        latest = p.stroke
        pointer = p.pointer != nil
        live = mode
        return true
    }

    // Called only after HELLO has cancelled active input. The query itself
    // never runs the sink. A higher stroke displaces the previous result.
    mutating func seal(_ id: UInt32, live mode: Bool, stroke: LiveStroke) -> LivePacket.Kind {
        retire(id)
        guard id >= latest else { return .ready }
        if id > latest {
            latest = id
            pointer = false
            live = mode
        }
        guard !pointer, live == mode else { return .ready }
        return stroke.completedEnd == id ? .readyFinished : .readySealed
    }
}

// No progress deltas or synthetic releases. Each valid frame carries the
// current displacement. A dropped END can only lead to a cancel.
struct LiveStroke {
    private(set) var current: UInt32 = 0
    private var high: UInt32 = 0
    private var finished: UInt32 = 0
    // Both END and CANCEL use .finished for wire compatibility. Only a
    // successful END sink is proof of a committed swipe.
    private(set) var completedEnd: UInt32 = 0
    private var axis: UInt8 = 0
    private var last: Int32 = 0
    private var direction = 0
    private var began: TimeInterval = 0
    private var updated: TimeInterval = 0
    typealias Sink = (Step,Double,Bool) -> Bool

    mutating func reject(_ id: UInt32) {
        high = max(id,high)
    }

    mutating func cancel(_ sink: Sink) {
        guard current != 0 else { return }
        current = 0
        _ = sink(.cancel,Double(last)/100_000,axis == 2)
    }
    @discardableResult
    mutating func expire(_ now: TimeInterval, _ sink: Sink) -> Bool {
        guard current != 0, now - updated >= 0.35 || now - began >= 30 else { return false }
        cancel(sink)
        return true
    }
    mutating func handle(_ p: LivePacket, at now: TimeInterval, sink: Sink) -> LivePacket.Kind {
        expire(now,sink)
        if p.kind == .idle {
            cancel(sink)
            return .echo
        }
        if p.stroke != current {
            if p.stroke == finished && finished != 0 {
                if p.kind == .end && completedEnd != finished { return .aborted }
                return .finished
            }
            guard p.stroke > high else { return .aborted }
            cancel(sink)
            high = p.stroke
            // An END without a preceding authenticated ACTIVE cannot move the desktop.
            guard p.kind == .active, sink(.begin,0,p.vertical) else { return .aborted }
            current = p.stroke
            began = now
            axis = p.axis
            last = 0
            direction = 0
        }
        guard axis == p.axis else { cancel(sink); return .aborted }
        if p.position != 0 {
            let sign = p.position < 0 ? -1 : 1
            guard direction == 0 || direction == sign else { cancel(sink); return .aborted }
            direction = sign
        }
        if last != p.position {
            guard sink(.update,p.progress,p.vertical) else { cancel(sink); return .aborted }
            last = p.position
        }
        updated = now
        if p.kind == .cancel {
            finished = current
            cancel(sink)
            return .finished
        }
        if p.kind == .end {
            guard abs(p.position) >= 50_000, sink(.end,p.progress,p.vertical) else {
                cancel(sink)
                return .aborted
            }
            finished = current
            completedEnd = current
            current = 0
            return .finished
        }
        return .echo
    }
}
