import Darwin
import Foundation

// The tablet measures the first fragment of successive frames against its
// own recent minimum transit time. Its clock need not match the Mac clock.
// Keep this estimate across route changes: both relays share the last hop.
struct DeliveryPace {
    private(set) var bps = 8_000_000
    private(set) var reports = 0, peakMS = 0
    private var frame: UInt32 = 0, losses: UInt32 = 0
    private var rate: Double = 0
    private var last = -Double.infinity, changed = -Double.infinity

    mutating func update(_ sample: VideoDelivery, lost: UInt32, at t: TimeInterval) {
        guard sample.frame > frame, t >= last else { return }
        let span = sample.frame-frame
        let resumed = t-last > 1
        let dropped = lost >= losses && !resumed ? lost-losses : 0
        frame = sample.frame
        losses = lost
        last = t
        reports += 1
        peakMS = max(peakMS,sample.delayMS)
        let measured = min(30_000_000,Double(sample.bytes)*8000/Double(sample.intervalMS))
        rate = resumed ? measured : rate + (measured-rate)*0.25
        // Frame retirements are an additional congestion hint, not a packet
        // loss percentage. Do not treat a sparse, static desktop as congestion.
        let frameLoss = Double(dropped)/Double(span)
        if sample.delayMS > 80 || frameLoss > 0.05 {
            guard t-changed >= 0.25 else { return }
            bps = max(1_000_000, min(bps*85/100,Int(rate*0.7)))
        } else if sample.delayMS < 25 && frameLoss < 0.02 && t-changed >= 0.15
                    && !resumed && span >= 2 && rate >= Double(bps)*0.35 {
            bps = min(30_000_000,bps*108/100)
        } else { return }
        changed = t
    }

    mutating func resetCounters() { reports = 0; peakMS = 0 }
}

// A new instance per display. Android's loss counter spans display changes.
struct VideoBudget {
    private(set) var delivery = DeliveryPace()

    mutating func receive(_ sample: VideoDelivery, at t: TimeInterval) {
        delivery.update(sample,lost:lastLoss ?? 0,at:t)
    }

    mutating func telemetry() -> (reports:Int, peakMS:Int) {
        defer { delivery.resetCounters() }
        return (delivery.reports,delivery.peakMS)
    }

    var encoderRate: Int {
        lightweight ? min(bitrate,delivery.bps*84/100) : bitrate
    }

    var wireRate: Int { min(delivery.bps,max(1_000_000,bitrate*(fast ? 125 : 135)/100)) }

    func picturePace(at t: TimeInterval, outstanding: Int, amount: Int, idr: Bool) -> Int {
        guard !fast, !idr else { return wireRate }
        // On ordered fallback retain the small-picture allowance when
        // receipts are clean. It may not exceed the measured delivery pace.
        let bps = packetBudget(at:t,outstanding:outstanding,amount:amount,idr:false)
        return min(delivery.bps,max(1_000_000,bps*135/100))
    }
    private(set) var bitrate: Int
    let lightweight: Bool
    private(set) var fast = false
    private var recoveringControl = false
    private var lastLoss: UInt32?
    private var lastFrame: UInt32 = 0
    private var lastFeedback: TimeInterval?
    private var blockedSince: TimeInterval?
    private var lastCut = -Double.infinity
    private var healthySince: TimeInterval?
    private var resumeAt: TimeInterval = 0
    private var controlAt: TimeInterval?
    private var cleanReceipts = 0
    private var progressAt: TimeInterval?
    private var lastFastBitrate = 8_000_000

    init(lightweight: Bool = false) {
        self.lightweight = lightweight
        bitrate = lightweight ? 650_000 : 12_000_000
    }

    mutating func setFast(_ enabled: Bool) {
        guard lightweight, fast != enabled else { return }
        // A momentary fallback must not reset congestion feedback and
        // re-enter the same burst on every route change.
        if fast { lastFastBitrate = bitrate }
        fast = enabled
        bitrate = enabled ? lastFastBitrate : 650_000
        healthySince = nil
        progressAt = nil
        cleanReceipts = 0
        lastCut = -.infinity
    }

    mutating func control(_ t: TimeInterval, recovering: Bool) {
        controlAt = t
        // During control recovery yield briefly, without revoking an
        // independently confirmed, already authorized video subscription.
        let entering = !recoveringControl && recovering
        recoveringControl = lightweight && recovering
        if entering {
            // Leave a short opening for the control handshake. Ordinary
            // packet loss must not hold the very IDR that repairs the gap.
            resumeAt = max(resumeAt,t+0.04)
            backOff(t)
        }
    }

    private mutating func backOff(_ t: TimeInterval, burst: Bool = false) {
        cleanReceipts = 0
        healthySince = nil
        guard t-lastCut >= 0.5 else { return }
        lastCut = t
        let floor = fast ? 1_600_000 : (lightweight ? 400_000 : 2_000_000)
        bitrate = max(floor,burst ? bitrate/2 : bitrate*2/3)
    }

    mutating func feedback(_ t: TimeInterval, sent: UInt32, received: UInt32, lost: UInt32,
                           relayBytes: Int = 0, ackDelay: TimeInterval? = nil, wantsKey: Bool = false) {
        let progress = received > lastFrame
        let baseline = lastLoss ?? lost
        let loss = lost > baseline ? lost - baseline : 0
        let overdue = t-(lastFeedback ?? t) > 0.36
        if progress || sent <= received { blockedSince = nil }
        else if blockedSince == nil { blockedSince = t }
        let nearLimit = lightweight && sent > received && sent-received >= (fast ? 16 : 10)
        // At 30 Hz a 330 ms round trip accounts for ten frames even on an
        // empty route. Hold the current quality only while real ACKs advance
        // promptly and at least half of the byte window is free.
        let ceiling = fast ? RelayWindow.fastByteLimit : RelayWindow.byteLimit
        let pressure = lightweight && relayBytes >= ceiling*3/4
        if lightweight {
            if wantsKey || pressure || loss > 0 || overdue || nearLimit || recoveringControl
                    || (progress && (ackDelay ?? .infinity) >= 0.33) {
                cleanReceipts = 0
            } else if progress {
                if t-(progressAt ?? t) > 0.18 { cleanReceipts = 0 }
                cleanReceipts = min(3,cleanReceipts+1)
                progressAt = t
            }
        }
        let lag = (nearLimit && (!progress || relayBytes >= ceiling/2 ||
                                (ackDelay ?? .infinity) >= 0.36)) ||
                  (pressure && (!progress || (ackDelay ?? .infinity) >= 0.36))
        if lag || loss > 0 || t-(blockedSince ?? t) >= 0.40 || (overdue && sent > lastFrame) {
            // Four missing pictures cost at least 66 ms at 60 Hz. Cut
            // once per cooldown even when several reports cover the gap.
            backOff(t,burst:loss >= 4)
        } else if nearLimit || pressure {
            healthySince = nil
        } else if progress && !overdue {
            if let start = healthySince, t-start >= 3 {
                if fast { bitrate = min(24_000_000,bitrate+1_000_000) }
                else { bitrate = lightweight ? min(8_000_000,bitrate+200_000) : min(48_000_000,bitrate+500_000) }
                healthySince = t
            } else if healthySince == nil { healthySince = t }
        } else if sent <= received || overdue {
            healthySince = nil
        }
        lastLoss = lost
        lastFeedback = t
        lastFrame = received
    }

    // A P frame split into three datagrams at 400 kbps used to monopolize
    // the serial writer across a full capture tick. Spend only spare receipt
    // window space. The compression target, IDR pacing and byte cap stay fixed.
    func packetBudget(at t:TimeInterval, outstanding:Int, amount:Int, idr:Bool) -> Int {
        guard lightweight, !fast, !idr, !recoveringControl, cleanReceipts >= 3,
              t-(progressAt ?? -.infinity) < 0.18, t-lastCut >= 0.5,
              t-(controlAt ?? -.infinity) < 0.30, amount <= 6_000,
              outstanding+amount <= RelayWindow.byteLimit*3/4 else { return bitrate }
        return max(bitrate,min(640_000,bitrate*8/5))
    }

    func wait(at t: TimeInterval, queued: Bool, sendingUntil: TimeInterval) -> TimeInterval {
        // Hold raw capture only. Keep both status and control sockets responsive.
        if (!lightweight && t-(controlAt ?? t) >= 0.30) || t-(lastFeedback ?? t) >= 0.36 { return 0.02 }
        // Overlap one hardware encode with the end of a send, never queue a
        // string of stale reference frames behind a large IDR. Recheck if
        // the sender finishes sooner than estimated.
        let delay = queued ? 0.002 : min(0.004, max(0,sendingUntil-t-0.006))
        return max(delay,resumeAt-t)
    }

    // Retransmissions never refresh either lease, even if authenticated.
    func permitsRepair(at t: TimeInterval) -> Bool {
        guard let lastFeedback else { return false }
        return t-lastFeedback < 0.36
    }
}

// Charge actual UDP bytes including tags and any parity. Never bank credit
// on a still screen. Only the ordered relay uses extended assembly windows.
struct VideoPacer {
    private var due: TimeInterval = 0
    private var group = 0

    static func relayRate(bytes: Int, idr: Bool, large: Bool, ordered: Bool, pace: Int) -> Double {
        // One scheduler for data, parity and subsequent repairs. Some hardware
        // IDRs exceed the soft encoder budget. Avoid a loop of doomed retries
        // by reserving enough time for the receiver's finite assembly deadline.
        let duration = large ? 0.70 : (idr ? (ordered ? 0.235 : 0.10) : (ordered ? 0.09 : 0.044))
        return max(Double(pace),Double(bytes)*8/duration)
    }

    static func wireBytes(_ size: Int, includeParity: Bool = true) -> Int {
        let n = (size+VideoWire.payload-1)/VideoWire.payload
        let parity = includeParity ? n/8 + (n%8 >= 2 ? 1 : 0) : 0
        return size + n*68 + parity*(VideoWire.payload+68)
    }

    static func rate(size: Int, idr: Bool, bitrate: Int, lightweight: Bool = false) -> Double {
        let bits = Double(wireBytes(size,includeParity:!lightweight || idr))*8
        if lightweight {
            // Bound large bursts on the ordered relay. Individual sleeps stay
            // short so the control worker can interleave with the packet train.
            return max(Double(bitrate)*1.35,bits/(idr ? 0.235 : 0.090))
        }
        // Aim to finish a P picture inside one 120 Hz tick and an IDR
        // inside one and a half. Keep the same 6x burst ceiling except
        // for oversized frames that would miss the receiver's deadline.
        let target = bits / (idr ? 0.012 : 0.006)
        let bounded = min(Double(bitrate)*6,target)
        return max(Double(bitrate)*3,bounded,bits/(idr ? 0.090 : 0.026))
    }

    func finish(at t: TimeInterval, bytes: Int, rate: Double) -> TimeInterval {
        max(t,due) + Double(bytes)*8/rate
    }

    mutating func delay(at t: TimeInterval, bytes: Int, rate: Double, lightweight: Bool = false) -> TimeInterval {
        if lightweight || t >= due || group >= 3 { group = 0 }
        let wait = group == 0 ? max(0,due-t) : 0
        due = finish(at:t,bytes:bytes,rate:rate)
        group += 1
        return wait
    }

    // If the scheduler missed a whole packet slot, count this packet as
    // the first in a fresh group. Never catch up with a fourth datagram.
    mutating func woke(at t: TimeInterval, bytes: Int, rate: Double) {
        if t >= due {
            due = finish(at:t,bytes:bytes,rate:rate)
            group = 1
        }
    }
}

// TL4 may fall back to one shared TCP relay. A successful local UDP write
// says nothing about its queue. Charge complete pictures including parity
// against the tablet's authenticated, per-display lastCompleted feedback.
struct RelayWindow {
    static let byteLimit = 32_000, fastByteLimit = 256_000
    private(set) var fast = false
    private var byteCeiling: Int { fast ? Self.fastByteLimit : Self.byteLimit }
    private var initialRetry: TimeInterval { fast ? 0.48 : 1.2 }
    static let baseFrames = 12, maxFrames = 16
    private var floorFrames: Int { fast ? 16 : Self.baseFrames }
    private var ceilingFrames: Int { fast ? 26 : Self.maxFrames }
    private(set) var frameLimit = baseFrames
    private var estimate: TimeInterval?
    private var measuredAt: TimeInterval?
    private var observations = 0
    private var peakLimit = baseFrames, extraFrames = 0, advances = 0
    private var frameWait: TimeInterval = 0, byteWait: TimeInterval = 0
    private var pending = [(id:UInt32,bytes:Int,sentAt:TimeInterval)]()
    private(set) var bytes = 0
    private(set) var ackDelay: TimeInterval?
    private var peakCount = 0, peakBytes = 0
    private var maxDelay: TimeInterval = 0
    private var blockedSince: TimeInterval?
    private var blockedTime: TimeInterval = 0
    private var keyPending = false
    private var largeKeyID: UInt32?
    private var retryAt: TimeInterval = 0
    private var retryDelay: TimeInterval = 1.2
    private var nextKeyRequest: TimeInterval = 0
    private var lastLoss: UInt32?
    // One early repair per decode frontier. A loss counter may already
    // include skipped P frames by the time a recovery IDR is sent.
    private var lossesAtAck: UInt32?
    private var requestedAt: UInt32?
    private var confirmedRequest = false
    private var lossAt: UInt32?
    // Raw capture may replace the pending surface while we pay down a
    // large prediction. No encoded reference is discarded for rate control.
    private var paceUntil: TimeInterval = 0
    private var countedUntil: TimeInterval = 0
    private var pacedTime: TimeInterval = 0
    private var keyWait: TimeInterval = 0
    private var keyRequests = 0, refreshes = 0, keys = 0, failures = 0
    private(set) var requiresKey = true
    private(set) var acknowledged: UInt32 = 0

    // Keep outstanding references and the authenticated decode frontier when
    // switching transport. Only future pacing and recovery timers change.
    mutating func setFast(_ enabled: Bool, at t: TimeInterval) {
        guard fast != enabled else { return }
        countPacing(t)
        paceUntil = 0; countedUntil = 0
        fast = enabled
        if keyPending { lossesAtAck = nil }
        resetEstimate()
        retryDelay = initialRetry
        if largeKeyID == nil { retryAt = t + retryDelay }
        observe(at:t)
    }

    var blocked: Bool {
        keyPending || pending.count >= frameLimit || bytes >= byteCeiling
    }

    // An ACK may lower the target after admission but before submit().
    // Complete the one encode already admitted at the old limit, otherwise
    // losing this P picture would break the reference chain.
    func rejectsEncoded(admittedLimit: Int) -> Bool {
        keyPending || bytes >= byteCeiling ||
            pending.count >= min(ceilingFrames,max(frameLimit,admittedLimit))
    }

    var retryInterval: TimeInterval {
        keyPending || bytes >= byteCeiling ? (fast ? 0.004 : 0.012) : 0.004
    }

    private mutating func resetEstimate() {
        frameLimit = floorFrames
        peakLimit = max(peakLimit,frameLimit)
        observations = 0
        estimate = nil
        measuredAt = nil
    }

    // Measure only ACKs of actual pictures, never repeated feedback, an IDR
    // transfer or a stalled buffer draining in a single burst. Reserve two
    // slots for scheduling and ACK coalescing. The byte limit is fixed per path.
    private mutating func measure(_ delay: TimeInterval, at t: TimeInterval) {
        if let previous = measuredAt {
            if t-previous < 0.012 { return }
            if t-previous >= 0.36 { resetEstimate() }
        }
        guard delay > 0, delay <= 0.55 else { resetEstimate(); return }
        measuredAt = t
        observations = min(4,observations+1)
        let old = estimate ?? delay
        let smoothed = old + min(0.08,max(-0.08,delay-old))*0.25
        estimate = smoothed
        guard observations == 4 else { return }
        let target = min(ceilingFrames,max(floorFrames,Int(ceil(smoothed*(fast ? 120 : 30)))+2))
        frameLimit = min(frameLimit+1,target)
        peakLimit = max(peakLimit,frameLimit)
    }

    func pacingDelay(at t: TimeInterval) -> TimeInterval {
        max(0,paceUntil-t)
    }

    // Limit sustained bursts by wire bytes as well as the encoder average.
    // Allow one frame's worth of slack. The packet train already paid for
    // part of this interval. Do not charge blocked/key time a second time.
    mutating func pace(start: TimeInterval, end: TimeInterval, amount: Int, bitrate: Int) {
        // Datagram packet trains are already spread over the frame interval.
        // Charging another full TCP serialization delay here would double
        // charge parity, particularly for two-fragment P pictures.
        guard !fast, !blocked, !requiresKey else { return }
        let seconds = Double(amount) * 8 / (Double(bitrate)*1.18)
        let until = start + min(0.15,seconds - 1.0/30)
        if until > end {
            paceUntil = until
            countedUntil = end
        }
    }

    private mutating func countPacing(_ t: TimeInterval) {
        let end = min(paceUntil,t)
        if end > countedUntil {
            pacedTime += end-countedUntil
            countedUntil = end
        }
    }

    // Keep the duration of a full window across sampling boundaries. Include
    // the first-IDR gate and recovery, never count raw surfaces or contents.
    private enum Hold { case idr, retry, bytes, frames }
    private var hold = Hold.frames
    private mutating func observe(at t: TimeInterval) {
        if let start = blockedSince {
            let delta = max(0,t-start)
            blockedTime += delta
            switch hold {
            case .idr: keyWait += delta
            case .retry: break // a failed send has no keyframe on the wire
            case .bytes: byteWait += delta
            case .frames: frameWait += delta
            }
        }
        hold = keyPending ? (pending.isEmpty ? .retry : .idr) : (bytes >= byteCeiling ? .bytes : .frames)
        blockedSince = blocked ? t : nil
        peakCount = max(peakCount,pending.count)
        peakBytes = max(peakBytes,bytes)
    }

    mutating func sample(at t: TimeInterval) -> (count:Int,bytes:Int,ackMS:Int,blockedMS:Int) {
        observe(at:t)
        let result = (peakCount,peakBytes,Int(maxDelay*1000),Int(blockedTime*1000))
        peakCount = pending.count
        peakBytes = bytes
        maxDelay = 0
        blockedTime = 0
        return result
    }

    mutating func windowSample(at t: TimeInterval) -> (limit:Int,peak:Int,extra:Int,acks:Int,frameMS:Int,byteMS:Int) {
        observe(at:t)
        defer {
            peakLimit = frameLimit
            extraFrames = 0; advances = 0; frameWait = 0; byteWait = 0
        }
        return (frameLimit,peakLimit,extraFrames,advances,Int(frameWait*1000),Int(byteWait*1000))
    }

    mutating func recovery(at t: TimeInterval) -> (requests:Int,refreshes:Int,keys:Int,failures:Int,keyMS:Int,paceMS:Int) {
        observe(at:t)
        countPacing(t)
        defer {
            keyRequests = 0; refreshes = 0; keys = 0; failures = 0
            keyWait = 0; pacedTime = 0
        }
        return (keyRequests,refreshes,keys,failures,Int(keyWait*1000),Int(pacedTime*1000))
    }

    mutating func sent(_ id: UInt32, bytes count: Int, key: Bool, at t: TimeInterval, largeKey: Bool = false) {
        if requiresKey {
            guard key else { failed(at:t); return }
            requiresKey = false
            keyPending = true
        }
        if key {
            keys += 1
            nextKeyRequest = t + (fast ? 0.20 : 0.45)
            clearRequest()
        }
        if pending.isEmpty { retryAt = t + retryDelay }
        if key && largeKey {
            // Also gate a periodic IDR behind its own ACK. An older P ACK
            // must not release it or shorten its selective repair window.
            largeKeyID = id
            keyPending = true
            retryAt = t + max(1.0,retryDelay)
        }
        pending.append((id,count,t))
        bytes += count
        if pending.count > floorFrames { extraFrames += 1 }
        if key || bytes >= byteCeiling/2 { resetEstimate() }
        observe(at:t)
    }

    // Advance only to an actual completed picture. Once a retry is due,
    // discard bookkeeping for old references and admit one *fresh* IDR.
    private mutating func clearRequest() {
        requestedAt = nil
        confirmedRequest = false
        lossAt = nil
    }

    mutating func feedback(_ received: UInt32, wantsKey: Bool, active: Bool, at t: TimeInterval,
                           lost: UInt32 = 0, allowFastRepair: Bool = false) -> Bool {
        defer { observe(at:t) }
        if wantsKey { keyRequests += 1 }
        // The tablet's loss count survives a display change. Seed only
        // from the initial feedback before any picture has been sent.
        if lastLoss == nil && requiresKey && received == 0 { lossesAtAck = lost }
        let newLoss = lost > (lastLoss ?? lost)
        lastLoss = max(lastLoss ?? lost,lost)
        ackDelay = nil
        let pressure = wantsKey || newLoss || bytes >= byteCeiling/2
        if pressure || t-(measuredAt ?? t) >= 0.36 { resetEstimate() }
        if let i = pending.firstIndex(where:{ $0.id == received }) {
            let delay = max(0,t-pending[i].sentAt)
            advances += 1
            if !pressure && !keyPending && pending.count >= 8 && requestedAt == nil {
                measure(delay,at:t)
            }
            ackDelay = delay
            maxDelay = max(maxDelay,delay)
            for frame in pending[...i] { bytes -= frame.bytes }
            pending.removeFirst(i+1)
            acknowledged = received
            lossesAtAck = lastLoss
            clearRequest()
            if largeKeyID == nil || largeKeyID == received {
                largeKeyID = nil
                keyPending = false
                retryDelay = initialRetry
                retryAt = t + retryDelay
            }
        }
        guard !requiresKey else { return false }
        // A soft request can be overtaken by delivery of the missing piece.
        // Match only the current decode frontier. One confirmed loss or a
        // repeated request at that frontier is sufficient. Remember requests
        // across packet trains, but retire them on any genuine ACK progress.
        if !keyPending && received == acknowledged {
            // The ACK for a fresh IDR may include all frames skipped on
            // the *old* chain. Never use that as evidence against this IDR.
            if newLoss && (ackDelay == nil || wantsKey) { lossAt = received }
            if wantsKey {
                if requestedAt == received || lossAt == received { confirmedRequest = true }
                requestedAt = received
            }
        }
        guard !active else { return false }
        // On UDP the tablet retires an incomplete IDR after 140–160 ms.
        // Require evidence that the missing range includes the IDR itself,
        // not just the discarded predictions preceding it. A soft request
        // alone, stale progress or a timer cannot release the first-IDR gate.
        var early = false
        if keyPending, largeKeyID == nil, fast, received == acknowledged, lost == lastLoss,
           let base = lossesAtAck, lost >= base, let key = pending.first, key.id > received {
            if wantsKey { requestedAt = received }
            early = allowFastRepair && requestedAt == received && lost-base == key.id-received
                && t-key.sentAt >= 0.24
        }
        let stalled = (keyPending || !pending.isEmpty) && t >= retryAt
        guard early || stalled || (confirmedRequest && !keyPending && t >= nextKeyRequest) else { return false }
        if keyPending {
            lossesAtAck = nil
            retryDelay = min(2.4,retryDelay*2)
        }
        refreshes += 1
        countPacing(t)
        restart()
        return true
    }

    // A partially sent IDR cannot be acknowledged. Never start an immediate
    // re-encode loop if a large picture missed its transport deadline.
    mutating func failed(at t: TimeInterval) {
        failures += 1
        lossesAtAck = nil
        countPacing(t)
        restart()
        keyPending = true
        requiresKey = false
        retryAt = t + retryDelay
        observe(at:t)
    }

    private mutating func restart() {
        largeKeyID = nil
        resetEstimate()
        clearRequest()
        paceUntil = 0
        countedUntil = 0
        pending.removeAll(keepingCapacity:true)
        bytes = 0
        keyPending = false
        requiresKey = true
    }
}

// One IDR, data fragments only. The wire's original authenticated envelopes
// are retained verbatim. Queued work holds indices, never packet copies.
struct RelayKeyRepair {
    let frame: UInt32
    let expires: TimeInterval
    private var packets: [Data?]
    private var attempts: [UInt8]
    private var remaining: Int
    private var nextRequest: TimeInterval = 0
    private(set) var nextBatch: TimeInterval = 0

    init?(frame: UInt32, size: Int, at t: TimeInterval) {
        guard frame != 0, size > 32*VideoWire.payload, size <= VideoWire.maxSize else { return nil }
        self.frame = frame
        expires = t + 1.1
        let count = (size+VideoWire.payload-1)/VideoWire.payload
        packets = Array(repeating:nil,count:count)
        attempts = Array(repeating:0,count:count)
        remaining = min(96,count/2)
    }

    mutating func save(_ packet: Data, index: Int) {
        if packets.indices.contains(index) { packets[index] = packet }
    }

    mutating func reserve(frame: UInt32, base: Int, mask: UInt64, at t: TimeInterval) -> [Int] {
        guard frame == self.frame, t >= nextRequest, t < expires, remaining > 0,
              base >= 0, base < packets.count, base % 64 == 0,
              mask != 0, mask.nonzeroBitCount <= 16, base + 64-mask.leadingZeroBitCount <= packets.count else { return [] }
        var bits = mask
        var indices = [Int]()
        while bits != 0 && remaining > 0 {
            let index = base + bits.trailingZeroBitCount
            bits &= bits-1
            guard attempts[index] < 2 else { continue }
            attempts[index] += 1
            remaining -= 1
            indices.append(index)
        }
        if !indices.isEmpty { nextRequest = t + 0.020 }
        return indices
    }

    mutating func beginBatch(at t: TimeInterval) { nextBatch = t + 0.020 }
    func packet(at index: Int) -> Data? { packets[index] }
}

// The capture callback is never allowed to wait for network I/O. Keep a
// bounded queue and drop to the next IDR if a reference would be skipped.
final class VideoSender: @unchecked Sendable {
    private struct Picture {
        let bytes: Data
        let idr: Bool
        let width, height: Int
        let created = ProcessInfo.processInfo.systemUptime
    }
    private let fd: Int32
    private let target: LiveEndpoint
    private let wire: VideoWire
    private let needKey: () -> Void
    private let queue = DispatchQueue(label:"dev.leo.touchlab.video.out",qos:.userInitiated)
    private let lock = NSLock()
    private var pending = [Picture]()
    private var waitingForKey = true
    private var active = false
    private var sendingUntil: TimeInterval = 0
    private var stopped = false
    private var until: TimeInterval = 0
    private var id: UInt32 = 0
    private var lastSent: UInt32 = 0
    private var completePictureSent = false
    private var budget: VideoBudget
    private var repairCache: RelayKeyRepair?
    private let lightweight: Bool
    private var requestedFast = false
    private var window = RelayWindow()
    private var admittedLimit = 0
    private var firstAck = false
    private var pacer = VideoPacer() // accessed only on the serial output queue
    private var sentAt: TimeInterval = 0
    private var frames = 0, totalBytes = 0, drops = 0, resolution = ""
    private var packetSeconds: TimeInterval = 0
    private var repairedPackets = 0, oversizedKeys = 0, largestKey = 0
    #if VIDEO_TEST && DEVICE_TEST
    private var simulatedBurst = ProcessInfo.processInfo.environment["TOUCHLAB_PROBE_BURST"] == "1" ? 3 : 0
    #elseif VIDEO_TEST && BURST_TEST
    private var simulatedBurst = 3
    #elseif VIDEO_TEST
    private var simulatedLoss = false
    #endif

    init(fd: Int32, target: LiveEndpoint, wire: VideoWire, lightweight: Bool = false, needKey: @escaping () -> Void) {
        self.fd = fd
        self.target = target
        self.wire = wire
        self.lightweight = lightweight
        budget = VideoBudget(lightweight:lightweight)
        self.needKey = needKey
    }
    deinit { _ = Darwin.close(fd) }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    var hasSentFrame: Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped && completePictureSent && (!lightweight || firstAck)
    }
    var startup: (sent:Bool,acked:Bool) {
        lock.lock(); defer { lock.unlock() }
        return (lastSent > 0,firstAck)
    }

    func setFast(_ enabled: Bool) {
        lock.withLock {
            // Route is outside the sealed TLV1 datagram. Neither the epoch
            // nor the ciphertext changes when the helper changes transport.
            requestedFast = lightweight && enabled
        }
    }

    func delivery(_ sample: VideoDelivery, at t: TimeInterval) {
        lock.withLock {
            guard lightweight, !stopped, t < until, sample.frame <= id,
                  budget.permitsRepair(at:t) else { return }
            budget.receive(sample,at:t)
        }
    }

    func encodingLimit() -> (wait: TimeInterval, bitrate: Int, fast: Bool) {
        lock.lock(); defer { lock.unlock() }
        let t = now
        // Switch at the next raw surface, never between admission and the
        // encoder callback. A smaller TCP window must not drop an admitted P.
        if requestedFast != budget.fast && !active {
            budget.setFast(requestedFast)
            window.setFast(requestedFast,at:t)
        }
        // Retain only the latest raw surface while the relay drains. Never
        // spend encoder work or fill the local queue with extra P pictures.
        if lightweight && window.blocked { return (window.retryInterval,budget.encoderRate,budget.fast) }
        if lightweight && active { return (0.002,budget.encoderRate,budget.fast) }
        let wait = budget.wait(at:t,queued:!pending.isEmpty,sendingUntil:sendingUntil)
        let delay = stopped ? 0.05 : max(wait,lightweight ? window.pacingDelay(at:t) : 0)
        if lightweight && delay == 0 { admittedLimit = window.frameLimit }
        return (delay,budget.encoderRate,budget.fast)
    }

    func control(_ t: TimeInterval, recovering: Bool) {
        lock.lock(); defer { lock.unlock() }
        budget.control(t,recovering:recovering)
    }

    func renew(_ t: TimeInterval, received: UInt32, lost: UInt32 = 0, wantsKey: Bool = false) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        if repairCache?.frame == received || !budget.permitsRepair(at:t) { repairCache = nil }
        until = t + 0.9
        if lightweight {
            let allowFast = requestedFast && budget.fast && budget.wait(at:t,queued:false,sendingUntil:0) == 0
            let refresh = window.feedback(received,wantsKey:wantsKey,active:active,at:t,lost:lost,
                                          allowFastRepair:allowFast)
            if refresh { repairCache = nil }
            firstAck = window.acknowledged > 0
            budget.feedback(t,sent:lastSent,received:window.acknowledged,lost:lost,
                            relayBytes:window.bytes,ackDelay:window.ackDelay,wantsKey:wantsKey)
            lock.unlock()
            if refresh { needKey() }
            return
        }
        if received > 0 && received <= lastSent { firstAck = true }
        budget.feedback(t,sent:lastSent,received:received,lost:lost)
        // An entirely lost final picture leaves no gap for the receiver to
        // notice on a static desktop. Refresh only if the sender went idle.
        let refresh = !stopped && lastSent > received && !active && t-sentAt >= 0.20
        lock.unlock()
        if refresh { needKey() }
    }
    func stop() {
        lock.lock()
        stopped = true
        repairCache = nil
        pending.removeAll()
        lock.unlock()
    }

    // The UI/feedback queue only validates and reserves a bounded batch.
    // Requests arriving during fragmentation run behind the current send.
    func repair(frame: UInt32, base: Int, mask: UInt64, at t: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        guard canRepair(frame,at:now),
              let indices = repairCache?.reserve(frame:frame,base:base,mask:mask,at:t),
              !indices.isEmpty else { return }
        queue.async { [weak self] in self?.sendRepair(frame,indices) }
    }

    private func canRepair(_ frame: UInt32, at t: TimeInterval) -> Bool {
        guard !stopped, let cache = repairCache, frame == cache.frame else { return false }
        guard t < until, t < cache.expires, budget.permitsRepair(at:t) else {
            repairCache = nil
            return false
        }
        return true
    }

    private func sendRepair(_ frame: UInt32,_ indices: [Int]) {
        lock.lock()
        let start = now
        guard canRepair(frame,at:start), let next = repairCache?.nextBatch else { lock.unlock(); return }
        if start < next {
            lock.unlock()
            queue.asyncAfter(deadline:.now()+(next-start)) { [weak self] in self?.sendRepair(frame,indices) }
            return
        }
        repairCache?.beginBatch(at:start)
        lock.unlock()
        for index in indices {
            lock.lock()
            guard canRepair(frame,at:now), let packet = repairCache?.packet(at:index) else { lock.unlock(); return }
            let rate = Double(budget.wireRate)
            lock.unlock()
            let delay = pacer.delay(at:now,bytes:packet.count,rate:rate,lightweight:true)
            if delay > 0 { usleep(useconds_t((delay*1_000_000).rounded(.up))) }
            lock.lock()
            defer { lock.unlock() }
            let t = now
            guard canRepair(frame,at:t) else { return }
            pacer.woke(at:t,bytes:packet.count,rate:rate)
            guard write(packet) else { return }
            totalBytes += packet.count
            repairedPackets += 1
        }
    }

    // Caller holds lock and checks the original session and send deadlines.
    private func write(_ packet: Data) -> Bool {
        var sa = target.socketAddress
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to:&sa) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { addr in
                packet.withUnsafeBytes { Darwin.sendto(fd,$0.baseAddress,packet.count,0,addr,size) == packet.count }
            }
        }
    }

    func sample() -> (Int,Int,Int,String) {
        lock.lock(); defer { lock.unlock() }
        let snapshot = (frames,totalBytes,drops,resolution)
        frames = 0; totalBytes = 0; drops = 0
        return snapshot
    }

    func relaySample() -> (count:Int,bytes:Int,ackMS:Int,blockedMS:Int,kbps:Int) {
        lock.lock(); defer { lock.unlock() }
        let s = window.sample(at:now)
        return (s.count,s.bytes,s.ackMS,s.blockedMS,budget.encoderRate/1000)
    }

    func deliverySample() -> (count:Int,peakMS:Int,kbps:Int,repairs:Int,oversized:Int,maxKey:Int) {
        lock.lock(); defer { lock.unlock() }
        let s = budget.telemetry()
        defer { repairedPackets = 0; oversizedKeys = 0; largestKey = 0 }
        return (s.reports,s.peakMS,budget.wireRate/1000,repairedPackets,oversizedKeys,largestKey)
    }

    func packetTimeMS() -> Int {
        lock.lock(); defer { lock.unlock() }
        defer { packetSeconds = 0 }
        return Int(packetSeconds*1000)
    }

    func recoverySample() -> (requests:Int,refreshes:Int,keys:Int,failures:Int,keyMS:Int,paceMS:Int) {
        lock.lock(); defer { lock.unlock() }
        return window.recovery(at:now)
    }

    func windowSample() -> (limit:Int,peak:Int,extra:Int,acks:Int,frameMS:Int,byteMS:Int) {
        lock.lock(); defer { lock.unlock() }
        return window.windowSample(at:now)
    }

    func submit(_ data: Data, _ idr: Bool, _ width: Int, _ height: Int) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        let reserved = admittedLimit
        admittedLimit = 0
        if lightweight && (active || window.rejectsEncoded(admittedLimit:reserved) || (window.requiresKey && !idr)) {
            drops += 1
            let retry = !active && !window.blocked && window.requiresKey
            lock.unlock()
            if retry { needKey() }
            return
        }
        if idr {
            drops += pending.count
            pending.removeAll(keepingCapacity:true)
            waitingForKey = false
        } else if waitingForKey || pending.count >= 3 {
            if !waitingForKey {
                drops += pending.count
                pending.removeAll(keepingCapacity:true)
            }
            drops += 1
            waitingForKey = true
            lock.unlock()
            needKey()
            return
        }
        pending.append(Picture(bytes:data,idr:idr,width:width,height:height))
        let schedule = !active
        active = true
        lock.unlock()
        if schedule { queue.async { [weak self] in self?.drain() } }
    }
    private func drain() {
        while true {
            lock.lock()
            guard !stopped, !pending.isEmpty else {
                active = false; lock.unlock(); return
            }
            let item = pending.removeFirst()
            id &+= 1
            let frame = id
            let ordered = lightweight && !budget.fast
            let parityEnabled = !ordered || item.idr
            var remaining = VideoPacer.wireBytes(item.bytes.count,includeParity:parityEnabled)
            let started = now
            let largeKey = lightweight && item.idr && item.bytes.count > 32*VideoWire.payload
            if largeKey {
                repairCache = RelayKeyRepair(frame:frame,size:item.bytes.count,at:started)
                queue.asyncAfter(deadline:.now()+1.1) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        if self.repairCache?.frame == frame { self.repairCache = nil }
                    }
                }
            }
            let bitrate = budget.encoderRate
            let pace = budget.picturePace(at:started,outstanding:window.bytes,amount:remaining,idr:item.idr)
            let rate = lightweight
                ? VideoPacer.relayRate(bytes:remaining,idr:item.idr,large:largeKey,ordered:ordered,pace:pace)
                : VideoPacer.rate(size:item.bytes.count,idr:item.idr,bitrate:bitrate)
            if lightweight && item.idr {
                largestKey = max(largestKey,remaining)
                if rate > Double(budget.wireRate) { oversizedKeys += 1 }
            }
            sendingUntil = pacer.finish(at:started,bytes:remaining,rate:rate)
            lock.unlock()
            var amount = 0
            let lifetime = ordered ? (item.idr ? 0.32 : 0.14) : (item.idr ? 0.138 : 0.067)
            let deadline = item.created + (largeKey ? 0.86 : lifetime)
            var sentAllData = false
            let success = wire.fragments(item.bytes,id:id,keyframe:item.idr,width:item.width,height:item.height,
                                         includeParity:parityEnabled) {
                packet,index,parity in
                remaining -= packet.count
                let delay = self.pacer.delay(at:self.now,bytes:packet.count,rate:rate,lightweight:self.lightweight)
                if delay > 0 { usleep(useconds_t((delay*1_000_000).rounded(.up))) }
                #if VIDEO_TEST && (DEVICE_TEST || BURST_TEST)
                if self.simulatedBurst > 0 && item.bytes.count > 32*VideoWire.payload {
                    self.simulatedBurst -= 1
                    #if DEVICE_TEST
                    if self.simulatedBurst == 0 { print("BURST frame=\(id) dropped=3") }
                    #endif
                    return true
                }
                #elseif VIDEO_TEST
                if !self.simulatedLoss && !parity && index == 1 {
                    self.simulatedLoss = true
                    return true
                }
                #endif
                self.lock.lock()
                defer { self.lock.unlock() }
                let time = self.now
                guard !self.stopped, time < self.until, time < deadline,
                      !largeKey || self.budget.permitsRepair(at:time) else { return false }
                self.pacer.woke(at:time,bytes:packet.count,rate:rate)
                self.sendingUntil = self.pacer.finish(at:time,bytes:remaining,rate:rate)
                guard self.write(packet) else { return false }
                if largeKey && !parity { self.repairCache?.save(packet,index:index) }
                // A receiver can present immediately after the last data
                // packet, while the optional final parity packet is paced.
                // Publish readiness under the send lock before a tap arrives.
                if !parity && (index+1)*VideoWire.payload >= item.bytes.count {
                    self.completePictureSent = true
                    sentAllData = true
                }
                amount += packet.count
                return true
            }
            lock.lock()
            sendingUntil = 0
            totalBytes += amount
            if lightweight { packetSeconds += now-started }
            // A late optional parity tail cannot invalidate a complete picture.
            if success || (lightweight && sentAllData && !stopped) {
                completePictureSent = true
                lastSent = id
                sentAt = now
                if lightweight {
                    window.sent(id,bytes:amount,key:item.idr,at:sentAt,largeKey:largeKey)
                    if !item.idr { window.pace(start:item.created,end:sentAt,amount:amount,bitrate:bitrate) }
                }
                frames += 1
                resolution = "\(item.width)×\(item.height)"
            } else if !stopped {
                drops += 1
                repairCache = nil
                if lightweight { window.failed(at:now) }
                if !pending.contains(where: { $0.idr }) {
                    drops += pending.count
                    pending.removeAll(keepingCapacity:true)
                    waitingForKey = true
                }
            }
            let retry = !lightweight && !success && !stopped && waitingForKey
            lock.unlock()
            if retry { needKey() }
        }
    }
}
