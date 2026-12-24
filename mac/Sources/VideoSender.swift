import Darwin
import Foundation

// The tablet measures the first fragment of successive frames against its
// own recent minimum transit time. Its clock need not match the Mac clock.
// Keep this estimate across route changes: both relays share the last hop.
struct DeliveryPace {
    private(set) var bps = 8_000_000
    private(set) var reports = 0, peakMS = 0
    private(set) var frame: UInt32 = 0
    private var losses: UInt32 = 0
    private var rate: Double = 0
    private var last = -Double.infinity, changed = -Double.infinity
    private var clearSince: TimeInterval?

    func clear(at t: TimeInterval) -> Bool {
        guard let clearSince else { return false }
        return t-last < 0.30 && t-clearSince >= 0.25
    }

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
        if resumed || sample.delayMS >= 25 || dropped > 0 { clearSince = nil }
        else if clearSince == nil { clearSince = t }
        if sample.delayMS > 80 || frameLoss > 0.05 {
            guard t-changed >= 0.25 else { return }
            // A retired reference also retires its predictions. A sparse
            // desktop's offered load is not the available link capacity.
            // Keep the stronger delay response, but avoid a second collapse
            // to near zero from the same loss already handled by feedback().
            let measuredCut = min(bps*85/100,Int(rate*0.7))
            bps = max(1_000_000,sample.delayMS > 80 ? measuredCut : max(bps*3/4,measuredCut))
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
    var relayCeiling: Int? {
        didSet { if relayCeiling != oldValue { probeSamples = 0 } }
    }
    private var deliveryLimit: Int {
        guard lightweight, let relayCeiling, relayCeiling > 0 else { return delivery.bps }
        return min(relayCeiling,delivery.bps)
    }

    mutating func receive(_ sample: VideoDelivery, at t: TimeInterval) {
        let previous = delivery.frame
        delivery.update(sample,lost:lastLoss ?? 0,at:t)
        guard delivery.frame > previous, fast, relayCeiling != nil else { return }
        // A soft key request can interrupt the ACK streak even when the
        // missing tail arrives intact. Independently verify actual traffic
        // for three fresh receiver intervals before probing the encoder.
        if t-probeAt >= 0.30 { probeSamples = 0 }
        probeAt = t
        if delivery.frame-previous >= 2 && sample.delayMS < 35
                && sample.bytes*8000 >= wireRate*sample.intervalMS*35/100 {
            probeSamples = min(3,probeSamples+1)
        } else { probeSamples = 0 }
    }

    mutating func telemetry() -> (reports:Int, peakMS:Int) {
        defer { delivery.resetCounters() }
        return (delivery.reports,delivery.peakMS)
    }

    var encoderRate: Int {
        lightweight ? min(bitrate,deliveryLimit*84/100) : bitrate
    }

    var wireRate: Int { min(deliveryLimit,max(1_000_000,bitrate*(fast ? 125 : 135)/100)) }

    func hasHeadroom(at t: TimeInterval, outstanding: Int, amount: Int) -> Bool {
        fast && !recoveringControl && cleanReceipts >= 3 && delivery.clear(at:t)
            && t-(progressAt ?? -.infinity) < 0.15 && t-lastCut >= 0.5
            && t-(controlAt ?? -.infinity) < 0.30
            && outstanding+amount <= RelayWindow.fastByteLimit/2
    }

    func picturePace(at t: TimeInterval, outstanding: Int, amount: Int, idr: Bool) -> Int {
        guard !idr else { return wireRate }
        if fast {
            // When both feedback paths are healthy, let a larger prediction
            // use measured headroom, without changing the encoder average.
            guard hasHeadroom(at:t,outstanding:outstanding,amount:amount) else { return wireRate }
            return min(deliveryLimit,wireRate*2,max(wireRate,amount*8*90))
        }
        // On ordered fallback retain the small-picture allowance when
        // receipts are clean. It may not exceed the measured delivery pace.
        let bps = packetBudget(at:t,outstanding:outstanding,amount:amount,idr:false)
        return min(deliveryLimit,max(1_000_000,bps*135/100))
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
    private var probeSamples = 0
    private var probeAt = -Double.infinity
    private var lastRaise = -Double.infinity

    init(lightweight: Bool = false, relayCeiling: Int? = nil) {
        self.lightweight = lightweight
        self.relayCeiling = lightweight ? relayCeiling : nil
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
        probeSamples = 0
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
        probeSamples = 0
        healthySince = nil
        guard t-lastCut >= 0.5 else { return }
        lastCut = t
        let floor = fast ? 1_600_000 : (lightweight ? 400_000 : 2_000_000)
        // Cut from the effective target. A high uncapped estimate must
        // not absorb the first congestion response on a limited relay.
        let current = lightweight && relayCeiling != nil ? encoderRate : bitrate
        bitrate = max(min(floor,current),burst ? current/2 : current*2/3)
    }

    mutating func feedback(_ t: TimeInterval, sent: UInt32, received: UInt32, lost: UInt32,
                           relayFrames: Int? = nil, relayBytes: Int = 0,
                           ackDelay: TimeInterval? = nil, wantsKey: Bool = false) {
        let progress = received > lastFrame
        let baseline = lastLoss ?? lost
        let loss = lost > baseline ? lost - baseline : 0
        let overdue = t-(lastFeedback ?? t) > 0.36
        // A local restart retires a chain without advancing the tablet's ACK.
        // Sequence gaps then include pictures that cannot be acknowledged.
        let waiting = relayFrames ?? (Int(sent)-Int(received))
        if progress || waiting <= 0 { blockedSince = nil }
        else if blockedSince == nil { blockedSince = t }
        let nearLimit = lightweight && waiting >= (fast ? 16 : 10)
        // At 30 Hz a 330 ms round trip accounts for ten frames even on an
        // empty route. Hold the current quality only while real ACKs advance
        // promptly and at least half of the byte window is free.
        let ceiling = fast ? RelayWindow.fastByteLimit : RelayWindow.byteLimit
        let pressure = lightweight && relayBytes >= ceiling*3/4
        let staleProgress = t-(progressAt ?? -.infinity) >= 0.18
        if fast && (staleProgress || wantsKey || recoveringControl) { healthySince = nil }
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
        if lag || loss > 0 || t-(blockedSince ?? t) >= 0.40 || (overdue && (waiting > 0 || progress)) {
            // Four missing pictures cost at least 66 ms at 60 Hz. Cut
            // once per cooldown even when several reports cover the gap.
            backOff(t,burst:loss >= 4)
        } else if nearLimit || pressure {
            healthySince = nil
            probeSamples = 0
        } else if progress && !overdue && (!fast || cleanReceipts > 0) {
            // A prompt, advancing ACK can be followed by an unchanged
            // viewport/heartbeat ACK. Only real progress earns a rate raise.
            let recovery = fast && bitrate < 8_000_000 && delivery.clear(at:t) ? 1.0 : 3.0
            let probe = fast && relayCeiling != nil && bitrate < deliveryLimit*84/100
                && probeSamples >= 3 && t-probeAt < 0.30 && t-max(lastRaise,lastCut) >= 0.65
                && cleanReceipts >= 3 && (ackDelay ?? .infinity) < 0.15
                && relayBytes < ceiling/2 && t-(controlAt ?? -.infinity) < 0.30
            if probe || t-(healthySince ?? t) >= recovery {
                if fast {
                    let limit = probe ? deliveryLimit*84/100 : 24_000_000
                    bitrate = min(limit,bitrate+1_000_000)
                    lastRaise = t
                    probeSamples = 0
                } else { bitrate = lightweight ? min(8_000_000,bitrate+200_000) : min(48_000_000,bitrate+500_000) }
                healthySince = t
            } else if healthySince == nil { healthySince = t }
        } else if overdue || (waiting <= 0 && (!fast || staleProgress)) {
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

    func wait(at t: TimeInterval, queued: Bool, sendingUntil: TimeInterval, encoded: Bool = false,
              overlapBytes: Int? = nil) -> TimeInterval {
        // Hold raw capture only. Keep both status and control sockets responsive.
        if (!lightweight && t-(controlAt ?? t) >= 0.30) || t-(lastFeedback ?? t) >= 0.36 { return 0.02 }
        // Overlap one hardware encode with the end of a send, never queue a
        // string of stale reference frames behind a large IDR. Recheck if
        // the sender finishes sooner than estimated.
        // An already encoded second frame needs no hardware lead. Burning
        // 14 ms of its 67 ms lifetime behind the writer can break the GOP.
        // Native-size VT callbacks during a swipe averaged about 20 ms.
        // Only a healthy, half-empty UDP window can overlap one observed
        // encoder latency. An encoded handoff keeps its 2 ms cap.
        var lead = fast ? (encoded ? 0.002 : 0.014) : 0.006
        if !encoded, !queued, let bytes = overlapBytes,
           hasHeadroom(at:t,outstanding:bytes,amount:0) {
            lead = relayCeiling != nil ? 0.020 : 2.0/120
        }
        let delay = queued ? (fast ? 0.00035 : 0.002) : min(0.004, max(0,sendingUntil-t-lead))
        return max(delay,resumeAt-t)
    }

    // Retransmissions never refresh either lease, even if authenticated.
    func permitsRepair(at t: TimeInterval) -> Bool {
        guard let lastFeedback else { return false }
        return t-lastFeedback < 0.36
    }

    // Leave part of the existing repair lifetime for the return path. Only
    // already reserved packets count. Neither the deadline nor the retry
    // budget changes when the target cannot be met.
    func repairRate(at t: TimeInterval, packets: Int, deadline: TimeInterval, reserve: TimeInterval) -> Double {
        let base = Double(wireRate)
        guard fast, !recoveringControl, t-(controlAt ?? -.infinity) < 0.30,
              permitsRepair(at:t), t < deadline, packets > 1 else { return base }
        let bits = Double(packets*(VideoWire.payload+68))*8
        let required = bits/max(0.001,deadline-t-reserve)
        return min(Double(deliveryLimit),base*1.25,max(base,required))
    }

    // A NACK for an earlier prediction can have less time left than the
    // current P train. Borrow at most two paced slots once per train, with
    // scheduling margin on both deadlines. Never interrupt an IDR or TCP.
    func repairSlots(at t: TimeInterval, packets: Int, expires: TimeInterval,
                     finish: TimeInterval, deadline: TimeInterval) -> TimeInterval? {
        guard fast, !recoveringControl, permitsRepair(at:t), t-(controlAt ?? -.infinity) < 0.30,
              (1...2).contains(packets), finish-t > 0.008 else { return nil }
        let cost = Double(packets*(VideoWire.payload+68))*8/Double(wireRate)
        guard cost <= 0.006, finish+cost+0.005 < deadline, t+cost+0.005 < expires else { return nil }
        return cost
    }
}

// Charge actual UDP bytes including tags and any parity. Never bank credit
// on a still screen. Only the ordered relay uses extended assembly windows.
struct VideoPacer {
    private var due: TimeInterval = 0
    private var group = 0
    private var relayPaidThrough: TimeInterval = 0

    // Charge the actual datagrams, including repairs and any oversized
    // deadline exceptions. Time before an idle screen cannot be banked.
    mutating func chargeRelay(at t: TimeInterval, bytes: Int, ceiling: Int?) {
        guard let ceiling, ceiling > 0 else { relayPaidThrough = 0; return }
        relayPaidThrough = max(t,relayPaidThrough) + Double(bytes)*8/Double(ceiling)
    }

    private static let ticksPerSecond: Double = {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return 1_000_000_000 * Double(scale.denom) / Double(scale.numer)
    }()

    // Calculate one absolute wakeup per slot. Relative sleeps include
    // time spent descheduled between computing a delay and going to sleep.
    // Never hold the sender lock or spin while waiting for a datagram.
    mutating func waitForSlot(bytes: Int, rate: Double, lightweight: Bool) {
        let start = mach_absolute_time()
        let delay = delay(at:ProcessInfo.processInfo.systemUptime,bytes:bytes,rate:rate,lightweight:lightweight)
        guard delay > 0 else { return }
        let deadline = start + UInt64((delay*Self.ticksPerSecond).rounded(.up))
        while mach_wait_until(deadline) == KERN_ABORTED {}
    }

    static func relayRate(bytes: Int, idr: Bool, large: Bool, ordered: Bool, pace: Int) -> Double {
        // One scheduler for data, parity and subsequent repairs. Some hardware
        // IDRs exceed the soft encoder budget. Avoid a loop of doomed retries
        // by reserving enough time for the receiver's finite assembly deadline.
        let duration = large ? 0.70 : (idr ? (ordered ? 0.235 : 0.10) : (ordered ? 0.09 : 0.044))
        return max(Double(pace),Double(bytes)*8/duration)
    }

    // Spend only the short idle interval since the preceding packet's paid
    // slot. The first delay() consumes that gap, including after repairs.
    // Never accumulate credit across frames or accelerate a backed-up train.
    func shortGapRate(at t: TimeInterval, bytes: Int, base: Double, delivery: Int,
                      relayCeiling: Int? = nil, largePrediction: Bool = false) -> Double {
        let idle = t-due
        guard due > 0, idle > 0, idle <= 0.06, base <= Double(delivery) else { return base }
        let bits = Double(bytes)*8
        let duration = bits/base
        let saved = min(idle,0.008,Double(4*(VideoWire.payload+68))*8/base,duration-1.0/90)
        guard saved > 0 else { return base }
        // All packets retain separate slots. A one-picture excursion is
        // bounded by four datagrams, 8 ms, 25% and the existing 30 Mbps cap.
        let boost = min(bits/(duration-saved),base*1.25,30_000_000)
        // The base may already include the minimum rate required to
        // finish before assembly expires. Do not boost that exception.
        guard let relayCeiling, relayCeiling > 0 else { return boost }
        // The 7.6 Mbps profile sustained 8.74 Mbps in a short Pad probe.
        // Only reuse the immediate idle gap on a healthy, full-rate P.
        // Keep both the long-term target and the 44 ms rescue rate intact.
        if largePrediction, relayCeiling == 7_600_000, base == Double(relayCeiling),
           relayPaidThrough > 0, t > relayPaidThrough {
            let credit = min(saved,t-relayPaidThrough,0.004)
            return min(boost,Double(delivery),8_400_000,bits/(duration-credit))
        }
        return max(base,min(boost,Double(relayCeiling)))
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

    // A wide prediction of at most twelve groups sends all data before
    // parity. Move a few milliseconds to the tail without borrowing time
    // from the next picture or any repair. The original rate still accounts
    // for the complete train, including its last paid packet slot.
    struct PredictionSplit {
        let dataRate, parityRate: Double
        let parityBytes, advanceUS: Int

        init?(budget: VideoBudget, headroom: Bool, repairPending: Bool, parts: Int,
              payload: Int, wireBytes: Int, base: Double) {
            guard budget.lightweight, budget.fast, headroom, !repairPending,
                  let cap = budget.relayCeiling, cap == 7_600_000, budget.wireRate == cap,
                  budget.encoderRate == cap*84/100, base > Double(cap),
                  (25...96).contains(parts) else { return nil }
            let dataBytes = payload + parts*68
            parityBytes = wireBytes-dataBytes
            guard parityBytes > 0 else { return nil }
            let data = Double(dataBytes)*8/base, parity = Double(parityBytes)*8/base
            // Advance by at most 4 KiB of the original schedule. Never
            // increase an already exceptional rate above 20 Mbps.
            let shift = min(0.003,parity*0.65,Double(4096*8)/base,data-data/1.10,
                            data-Double(dataBytes)*8/20_000_000)
            guard shift > 0 else { return nil }
            dataRate = Double(dataBytes)*8/(data-shift)
            parityRate = Double(parityBytes)*8/(parity+shift)
            // The last data fragment is written at the start of its slot.
            let preceding = (parts-1)*(VideoWire.payload+68)
            advanceUS = Int((shift*1_000_000*Double(preceding)/Double(dataBytes)).rounded())
        }
    }

    func finish(at t: TimeInterval, bytes: Int, rate: Double, split: PredictionSplit? = nil) -> TimeInterval {
        guard let split else { return max(t,due) + Double(bytes)*8/rate }
        let parity = min(split.parityBytes,bytes)
        return max(t,due) + Double(bytes-parity)*8/split.dataRate + Double(parity)*8/split.parityRate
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
    var inFlight: Int { pending.count }
    private(set) var bytes = 0
    private(set) var ackDelay: TimeInterval?
    private var peakCount = 0, peakBytes = 0
    private var maxDelay: TimeInterval = 0
    private var blockedSince: TimeInterval?
    private var blockedTime: TimeInterval = 0
    private var keyPending = false
    private var largeKeyID: UInt32?
    private var retryAt: TimeInterval = 0
    private var expiredPredictionAt: TimeInterval?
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
    private var largeSent = 0, largeAck = 0, largeEarly = 0, largeTimeout = 0
    private var largePeak = 0, largeWaitMS = 0

    mutating func keySample() -> (Int,Int,Int,Int,Int,Int) {
        defer { largeSent = 0; largeAck = 0; largeEarly = 0; largeTimeout = 0; largePeak = 0; largeWaitMS = 0 }
        return (largeSent,largeAck,largeEarly,largeTimeout,largePeak,largeWaitMS)
    }
    private(set) var requiresKey = true
    private(set) var acknowledged: UInt32 = 0

    // Keep outstanding references and the authenticated decode frontier when
    // switching transport. Only future pacing and recovery timers change.
    mutating func setFast(_ enabled: Bool, at t: TimeInterval) {
        guard fast != enabled else { return }
        countPacing(t)
        paceUntil = 0; countedUntil = 0
        fast = enabled
        expiredPredictionAt = nil
        if keyPending { lossesAtAck = nil }
        resetEstimate()
        retryDelay = initialRetry
        if largeKeyID == nil { retryAt = t + retryDelay }
        observe(at:t)
    }

    var blocked: Bool {
        keyPending || pending.count >= frameLimit || bytes >= byteCeiling
    }

    private var brokenReference: Bool {
        confirmedRequest && requestedAt == acknowledged && lossAt == acknowledged
    }

    // Reserve the current prediction before admitting *one* concurrent
    // hardware encode. Never overlap the IDR gate or an ordered relay.
    func canOverlap(sending bytesInFlight: Int, held: Int = 0) -> Bool {
        fast && !requiresKey && !keyPending && !brokenReference && bytesInFlight > 0 &&
            pending.count + (held > 0 ? 2 : 1) < frameLimit && held >= 0 &&
            bytes + bytesInFlight + held < byteCeiling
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
            expiredPredictionAt = nil
            keys += 1
            nextKeyRequest = t + (fast ? 0.20 : 0.45)
            clearRequest()
        }
        if pending.isEmpty { retryAt = t + retryDelay }
        if key && largeKey {
            largeSent += 1
            largePeak = max(largePeak,count)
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

    // A busy writer can span several feedback cycles. Once the tablet has
    // both retired a reference and requested an IDR at the same frontier,
    // do not send another queued dependent P just to wait for an idle ACK.
    mutating func recoverAfterSend(at t: TimeInterval) -> Bool {
        guard fast, !keyPending, !requiresKey, !pending.isEmpty, brokenReference,
              t >= nextKeyRequest else { return false }
        refreshes += 1
        countPacing(t)
        restart()
        observe(at:t)
        return true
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
            if largeKeyID == received {
                largeAck += 1
                largeWaitMS = max(largeWaitMS,Int(delay*1000))
            }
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
        // On UDP the tablet retires a small incomplete IDR after 140–160 ms.
        // Require evidence that the missing range includes the IDR itself,
        // not just the discarded predictions preceding it. A soft request
        // alone, stale progress or a timer cannot release the first-IDR gate.
        // A P train cut off locally cannot finish on the tablet. Allow one
        // fresh IDR after a receiver feedback cycle, without advancing the
        // ACK or shortening the retry timer for a failed IDR or socket write.
        var early = false
        if let expired = expiredPredictionAt, fast, allowFastRepair, keyPending,
           pending.isEmpty, received >= acknowledged, lost == lastLoss,
           t-expired >= 0.08, t >= nextKeyRequest {
            early = true
        }
        if keyPending, largeKeyID == nil, fast, received == acknowledged, lost == lastLoss,
           let base = lossesAtAck, lost >= base, let key = pending.first, key.id > received {
            if wantsKey { requestedAt = received }
            early = allowFastRepair && requestedAt == received && lost-base == key.id-received
                && t-key.sentAt >= 0.24
        }
        // For a large recovery IDR, the Pad may still be receiving repairs
        // for up to 1.1 s. Its cumulative loss frontier can prove that the
        // IDR has already been retired: no later P can pass this ACK gate.
        // Require a key request at *that* frontier, after the 400 ms idle
        // grace. Keep the ordinary timeout for startup, route changes,
        // stale ACKs, a partial loss range and every subsequent retry.
        if keyPending, let id = largeKeyID, fast, received > 0, received == acknowledged,
           lost == lastLoss, let base = lossesAtAck, lost > base, id > received,
           lost-base == id-received, let key = pending.last, key.id == id,
           t-key.sentAt >= 0.40 {
            if wantsKey { requestedAt = received }
            early = allowFastRepair && requestedAt == received
        }
        let stalled = (keyPending || !pending.isEmpty) && t >= retryAt
        guard early || stalled || (confirmedRequest && !keyPending && t >= nextKeyRequest) else { return false }
        if let id = largeKeyID, let key = pending.last, key.id == id {
            if stalled { largeTimeout += 1 } else { largeEarly += 1 }
            largeWaitMS = max(largeWaitMS,Int((t-key.sentAt)*1000))
        }
        if keyPending && !(early && expiredPredictionAt != nil) {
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
    mutating func failed(at t: TimeInterval, expiredPrediction: Bool = false) {
        failures += 1
        let canRefresh = expiredPrediction && fast && acknowledged > 0 && !keyPending && !requiresKey
        lossesAtAck = nil
        countPacing(t)
        restart()
        if canRefresh { expiredPredictionAt = t }
        keyPending = true
        requiresKey = false
        retryAt = t + retryDelay
        observe(at:t)
    }

    private mutating func restart() {
        expiredPredictionAt = nil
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
    private var queued = Set<Int>()
    var queuedCount: Int { queued.count }
    private var remaining: Int
    private(set) var unsent = 0, duplicates = 0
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
        while bits != 0 && queued.count < remaining {
            let index = base + bits.trailingZeroBitCount
            bits &= bits-1
            guard attempts[index] < 2 else { continue }
            // The three stripes are interleaved. A higher index reaching
            // sendto does not imply any of the preceding slots were sent.
            guard packets[index] != nil else { unsent += 1; continue }
            guard queued.insert(index).inserted else { duplicates += 1; continue }
            indices.append(index)
        }
        if !indices.isEmpty { nextRequest = t + 0.020 }
        return indices
    }

    mutating func sent(_ index: Int) {
        guard queued.remove(index) != nil else { return }
        attempts[index] += 1
        remaining -= 1
    }

    mutating func release(_ indices: ArraySlice<Int>) { queued.subtract(indices) }
    mutating func beginBatch(at t: TimeInterval) { nextBatch = t + 0.020 }
    func packet(at index: Int) -> Data? { packets[index] }
}

// A lost prediction can otherwise trigger a multi-hundred KB IDR. Retain
// at most eight complete sets of 32 sealed data fragments, never parity.
struct PredictionRepair {
    static let maxParts = 32
    private struct Entry {
        let frame: UInt32
        let deadline: TimeInterval
        let packets: [Data]
        var requested = false
    }
    private var recent = [Entry]()
    private var nextRequest: TimeInterval = 0

    func repairPending(at t: TimeInterval) -> Bool {
        recent.contains { $0.requested && t < $0.deadline }
    }

    mutating func remember(_ frame: UInt32, packets: [Data], at t: TimeInterval) {
        recent.removeAll { t >= $0.deadline || frame &- $0.frame >= 8 }
        guard (1...Self.maxParts).contains(packets.count),
              !packets.contains(where:{ $0.isEmpty }) else { return }
        recent.append(Entry(frame:frame,deadline:t+0.18,packets:packets))
    }

    mutating func acknowledge(_ frame: UInt32, at t: TimeInterval) {
        recent.removeAll { $0.frame <= frame || t >= $0.deadline }
    }

    mutating func reserve(_ frame: UInt32, base: Int, mask: UInt64, at t: TimeInterval) -> [Int] {
        guard t >= nextRequest, base == 0, mask != 0, mask.nonzeroBitCount <= 8,
              let i = recent.firstIndex(where:{ $0.frame == frame }),
              !recent[i].requested, t < recent[i].deadline else { return [] }
        // 0xff is the old whole-frame request. Never map it onto just the
        // first stripe of a larger picture, or send a partial invalid mask.
        let count = recent[i].packets.count
        guard mask == 0xff ? count <= 8 : mask >> count == 0 else { return [] }
        let indices = recent[i].packets.indices.filter { mask & (1 << $0) != 0 }
        if !indices.isEmpty {
            recent[i].requested = true
            nextRequest = t+0.020
        }
        return indices
    }

    func packet(_ frame: UInt32, index: Int, at t: TimeInterval) -> Data? {
        guard let entry = recent.first(where:{ $0.frame == frame }), entry.requested,
              t < entry.deadline, entry.packets.indices.contains(index) else { return nil }
        return entry.packets[index]
    }
}

// Attribute elapsed time from a refused encode to the next check, including
// dispatch latency. Split an open wait at each sample without counting it twice.
struct AdmissionWaits {
    enum Reason: Int, CaseIterable { case window, writer, queued, tail, paced, feedback }
    private var seconds = [TimeInterval](repeating:0,count:Reason.allCases.count)
    private var reason: Reason?
    private var since: TimeInterval = 0

    mutating func mark(_ next: Reason?, at t: TimeInterval) {
        if let reason { seconds[reason.rawValue] += max(0,t-since) }
        reason = next
        since = t
    }

    mutating func sample(at t: TimeInterval) -> (Int,Int,Int,Int,Int,Int) {
        mark(reason,at:t)
        func milliseconds(_ reason: Reason) -> Int {
            let i = reason.rawValue
            defer { seconds[i] = 0 }
            return Int((seconds[i]*1000).rounded())
        }
        return (milliseconds(.window),milliseconds(.writer),milliseconds(.queued),
                milliseconds(.tail),milliseconds(.paced),milliseconds(.feedback))
    }
}

// Stop the data timer at the last source fragment. Optional trailing
// parity is still charged to the writer and to the normal byte counters.
struct PredictionTiming {
    typealias Counters = (Int,Int,Int,Int,Int,Int)
    typealias Sample = (train: Counters, burst: Counters, split: Counters)
    private var total = 0, large = 0, slow = 0, peakMS = 0, peakBytes = 0, wide = 0
    private var elapsedUS = 0, over64 = 0, boosted = 0, savedUS = 0, rescued = 0
    private var splitCount = 0, advanceUS = 0, splitUS = 0, splitBytes = 0
    private var largePayload = 0, totalPayload = 0

    mutating func completed(parts: Int, payload: Int, wireBytes: Int, elapsed: TimeInterval, extended: Bool,
                            pace: Int, base: Double, rate: Double, split: VideoPacer.PredictionSplit?) {
        total += 1
        totalPayload += payload
        guard parts > 24 else { return }
        large += 1
        largePayload += payload
        let us = Int((elapsed*1_000_000).rounded())
        elapsedUS += us
        if let split {
            splitCount += 1
            advanceUS += split.advanceUS
            splitUS += us
            splitBytes += wireBytes
        }
        if parts > 64 { over64 += 1 }
        if base > Double(pace) { rescued += 1 }
        if rate > base {
            boosted += 1
            savedUS += Int((Double(wireBytes)*8_000_000*(1/base-1/rate)).rounded())
        }
        if elapsed >= 0.033 { slow += 1 }
        peakMS = max(peakMS,Int(elapsed*1000))
        peakBytes = max(peakBytes,wireBytes)
        if extended { wide += 1 }
    }

    mutating func sample() -> Sample {
        defer { self = Self() }
        return ((total,large,slow,peakMS,peakBytes,wide),
                (large,elapsedUS,over64,boosted,savedUS,rescued),
                (splitCount,advanceUS,splitUS,splitBytes,largePayload,totalPayload))
    }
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
    private var sendingPrediction = 0
    private var stopped = false
    private var until: TimeInterval = 0
    private var id: UInt32 = 0
    private var lastSent: UInt32 = 0
    // A single serial writer can have only one complete data train whose
    // optional parity tail has not settled. Never infer this from id alone.
    private var tail: (frame:UInt32, written:TimeInterval, bytes:Int, key:Bool, large:Bool)?
    private var lastDataAt: TimeInterval = 0
    private var completePictureSent = false
    private var budget: VideoBudget
    private var repairCache: RelayKeyRepair?
    private var predictions = PredictionRepair()
    private struct UrgentRepair {
        let frame: UInt32
        let indices: [Int]
        let deadline: TimeInterval
    }
    private var urgentRepair: UrgentRepair?
    private var unsent = 0, duplicates = 0, reserved = 0, repairWaitMS = 0
    private var predictionRequests = 0, predictionPackets = 0
    private let lightweight: Bool
    private var requestedFast = false
    private var window = RelayWindow()
    // A loss can be confirmed while VT is still encoding the old prediction.
    // Reject that prediction without queuing another request for the same IDR.
    private var refreshRequested = false
    private var admittedLimit = 0
    private var firstAck = false
    private var pacer = VideoPacer() // accessed only on the serial output queue
    private var sentAt: TimeInterval = 0
    private var frames = 0, totalBytes = 0, drops = 0, resolution = ""
    private var packetSeconds: TimeInterval = 0
    private var predictionTiming = PredictionTiming()
    private var admission = AdmissionWaits()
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

    // Exact sent IDs, including gaps where a partially transmitted frame
    // was abandoned. Accessed under the existing sender lock.
    private var sentIDs = [UInt32](repeating:0,count:512)
    func transmitted(_ number: UInt32) -> Bool {
        lock.withLock { !stopped && number > 0 && sentIDs[Int(number % 512)] == number }
    }

    var hasSentFrame: Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped && completePictureSent && (!lightweight || firstAck)
    }
    var startup: (sent:Bool,acked:Bool) {
        lock.lock(); defer { lock.unlock() }
        return (lastSent > 0,firstAck)
    }

    func setFast(_ enabled: Bool, relayCeiling: Int? = nil) {
        lock.withLock {
            // Route is outside the sealed TLV1 datagram. Neither the epoch
            // nor the ciphertext changes when the helper changes transport.
            requestedFast = lightweight && enabled
            budget.relayCeiling = lightweight ? relayCeiling : nil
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
        admissionLimit(encoded:false)
    }

    func handoffLimit() -> (wait: TimeInterval, bitrate: Int, fast: Bool) {
        admissionLimit(encoded:true)
    }

    private func admissionLimit(encoded: Bool) -> (wait: TimeInterval, bitrate: Int, fast: Bool) {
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
        if lightweight && window.blocked {
            admission.mark(.window,at:t)
            return (window.retryInterval,budget.encoderRate,budget.fast)
        }
        if lightweight && active && (!requestedFast || !window.canOverlap(sending:sendingPrediction)) {
            admission.mark(pending.isEmpty ? .writer : .queued,at:t)
            return (budget.fast && !pending.isEmpty ? 0.00035 : 0.002,budget.encoderRate,budget.fast)
        }
        let overlap = requestedFast && sendingPrediction > 0 ? window.bytes+sendingPrediction : nil
        let wait = budget.wait(at:t,queued:!pending.isEmpty,sendingUntil:sendingUntil,encoded:encoded,
                               overlapBytes:overlap)
        let pace = lightweight && !stopped ? window.pacingDelay(at:t) : 0
        let delay = stopped ? 0.05 : max(wait,pace)
        if lightweight {
            // Query the same budget without a writer to isolate feedback/recovery.
            if stopped || delay == 0 { admission.mark(nil,at:t) }
            else if pace > wait { admission.mark(.paced,at:t) }
            else if budget.wait(at:t,queued:false,sendingUntil:0) >= wait { admission.mark(.feedback,at:t) }
            else { admission.mark(pending.isEmpty ? .tail : .queued,at:t) }
        }
        if lightweight && delay == 0 { admittedLimit = window.frameLimit }
        return (delay,budget.encoderRate,budget.fast)
    }

    // Speculative VT work never owns a network slot. Only overlap a second
    // prediction on a confirmed fast path, with a short writer tail at most.
    // The completed frame must acquire its own grant through encodingLimit.
    func lookaheadRate(_ heldBytes: Int) -> Int? {
        lock.withLock {
            let t = now
            guard lightweight, !stopped, requestedFast, budget.fast, firstAck,
                  !waitingForKey, !refreshRequested,
                  budget.permitsRepair(at:t),
                  budget.wait(at:t,queued:false,sendingUntil:sendingUntil,
                              overlapBytes:window.bytes+sendingPrediction) == 0 else { return nil }
            var sending = sendingPrediction
            var held = 0
            if heldBytes != 0 || !pending.isEmpty {
                // Count one small P either awaiting handoff or just queued
                // before drain() starts. Never speculate across both.
                guard urgentRepair == nil, (repairCache?.queuedCount ?? 0) == 0 else { return nil }
                let payload: Int
                if heldBytes != 0 {
                    guard pending.isEmpty, active, sending > 0, sendingUntil-t <= 0.012 else { return nil }
                    payload = heldBytes
                } else {
                    guard active, sending > 0 || sendingUntil == 0, sendingUntil-t <= 0.002, pending.count == 1,
                          let next = pending.first, !next.idr, t-next.created < 0.002 else { return nil }
                    payload = next.bytes.count
                }
                guard (1...8*VideoWire.payload).contains(payload) else { return nil }
                let cost = VideoPacer.wireBytes(payload)
                let duration = Double(cost*8)/Double(budget.wireRate)
                guard duration <= 0.012, max(0,sendingUntil-t)+duration <= 2.0/120,
                      budget.hasHeadroom(at:t,outstanding:window.bytes+sending,amount:cost) else { return nil }
                if sending == 0 { sending = cost } else { held = cost }
            } else if active {
                guard sending > 0 else { return nil }
                if sendingUntil-t > 0.012 {
                    guard budget.relayCeiling != nil, urgentRepair == nil, sendingUntil-t <= 2.0/120,
                          budget.hasHeadroom(at:t,outstanding:window.bytes,amount:sending) else { return nil }
                }
            }
            guard window.canOverlap(sending:max(1,sending),held:held),
                  window.bytes + sending + held < RelayWindow.fastByteLimit/2 else { return nil }
            return budget.encoderRate
        }
    }

    func control(_ t: TimeInterval, recovering: Bool) {
        lock.lock(); defer { lock.unlock() }
        budget.control(t,recovering:recovering)
    }

    // Caller holds the sender lock. Invalidate both the packet store and
    // the serial writer's reservation before changing reference chains.
    private func clearPredictions() {
        predictions = PredictionRepair()
        urgentRepair = nil
    }

    func renew(_ t: TimeInterval, received: UInt32, lost: UInt32 = 0, wantsKey: Bool = false) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        if lightweight && received > lastSent {
            // Publish on demand so this ACK takes the normal feedback path
            // exactly once. An impossible ACK cannot retire a repair cache.
            guard let tail, received == tail.frame, t >= tail.written, t < until else {
                lock.unlock(); return
            }
            window.sent(received,bytes:tail.bytes,key:tail.key,at:tail.written,largeKey:tail.large)
            lastSent = received
            lastDataAt = tail.written
            self.tail = nil
        } else if lightweight && received != 0 && received == lastSent && t < lastDataAt {
            // A pre-completion report could have waited behind the drain lock.
            lock.unlock(); return
        }
        if !budget.permitsRepair(at:t) {
            repairCache = nil
            clearPredictions()
        } else if repairCache?.frame == received { repairCache = nil }
        until = t + 0.9
        if lightweight {
            let allowFast = requestedFast && budget.fast && (repairCache?.queuedCount ?? 0) == 0
                && budget.wait(at:t,queued:false,sendingUntil:0) == 0
            let refresh = window.feedback(received,wantsKey:wantsKey,active:active,at:t,lost:lost,
                                          allowFastRepair:allowFast)
            if refresh {
                refreshRequested = true
                repairCache = nil
                clearPredictions()
            } else {
                predictions.acknowledge(window.acknowledged,at:t)
                if let job = urgentRepair, job.frame <= window.acknowledged { urgentRepair = nil }
            }
            firstAck = window.acknowledged > 0
            budget.feedback(t,sent:lastSent,received:window.acknowledged,lost:lost,relayFrames:window.inFlight,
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
        clearPredictions()
        pending.removeAll()
        lock.unlock()
    }

    // The UI/feedback queue only validates and reserves a bounded batch.
    // The serial writer may claim a short prediction repair between packets.
    // The queued fallback checks ownership to prevent a second transmission.
    func repair(frame: UInt32, base: Int, mask: UInt64, at t: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        guard lightweight, !stopped, t < until, budget.permitsRepair(at:t) else { return }
        if frame == repairCache?.frame {
            guard canRepair(frame,at:now) else { return }
            let before = (repairCache?.unsent ?? 0,repairCache?.duplicates ?? 0)
            let indices = repairCache?.reserve(frame:frame,base:base,mask:mask,at:t) ?? []
            unsent += (repairCache?.unsent ?? 0)-before.0
            duplicates += (repairCache?.duplicates ?? 0)-before.1
            guard !indices.isEmpty else { return }
            reserved += indices.count
            queue.async { [weak self] in self?.sendRepair(frame,indices,requested:t) }
        } else if budget.fast && requestedFast && frame > window.acknowledged {
            let indices = predictions.reserve(frame,base:base,mask:mask,at:t)
            guard !indices.isEmpty else { return }
            predictionRequests += 1
            let deadline = t+0.04
            if indices.count <= 2 && sendingPrediction > 0 && urgentRepair == nil {
                urgentRepair = UrgentRepair(frame:frame,indices:indices,deadline:deadline)
                queue.async { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    guard self.urgentRepair?.frame == frame else { self.lock.unlock(); return }
                    self.urgentRepair = nil
                    self.lock.unlock()
                    self.sendPrediction(frame,indices,deadline:deadline)
                }
            } else {
                queue.async { [weak self] in self?.sendPrediction(frame,indices,deadline:deadline) }
            }
        }
    }

    private func prediction(_ frame: UInt32, index: Int, deadline: TimeInterval) -> Data? {
        let t = now
        guard !stopped, budget.fast, requestedFast, t < until, t < deadline,
              budget.permitsRepair(at:t) else { return nil }
        return predictions.packet(frame,index:index,at:t)
    }

    private func sendPrediction(_ frame: UInt32, _ indices: [Int], deadline: TimeInterval) {
        for (offset,index) in indices.enumerated() {
            lock.lock()
            guard let packet = prediction(frame,index:index,deadline:deadline) else { lock.unlock(); return }
            let rate = budget.repairRate(at:now,packets:indices.count-offset,deadline:deadline,reserve:0.016)
            lock.unlock()
            pacer.waitForSlot(bytes:packet.count,rate:rate,lightweight:true)
            lock.lock()
            defer { lock.unlock() }
            guard prediction(frame,index:index,deadline:deadline) != nil else { return }
            pacer.woke(at:now,bytes:packet.count,rate:rate)
            guard write(packet) else { return }
            totalBytes += packet.count
            predictionPackets += 1
        }
    }

    private func canRepair(_ frame: UInt32, at t: TimeInterval) -> Bool {
        guard !stopped, let cache = repairCache, frame == cache.frame else { return false }
        guard t < until, t < cache.expires, budget.permitsRepair(at:t) else {
            repairCache = nil
            return false
        }
        return true
    }

    private func sendRepair(_ frame: UInt32,_ indices: [Int], requested: TimeInterval) {
        lock.lock()
        let start = now
        guard canRepair(frame,at:start), let next = repairCache?.nextBatch else { lock.unlock(); return }
        if start < next {
            lock.unlock()
            queue.asyncAfter(deadline:.now()+(next-start)) { [weak self] in self?.sendRepair(frame,indices,requested:requested) }
            return
        }
        repairCache?.beginBatch(at:start)
        repairWaitMS = max(repairWaitMS, Int((start-requested)*1000))
        lock.unlock()
        for (offset,index) in indices.enumerated() {
            lock.lock()
            guard canRepair(frame,at:now), let cache = repairCache, let packet = cache.packet(at:index) else {
                lock.unlock(); return
            }
            let rate = requestedFast
                ? budget.repairRate(at:now,packets:cache.queuedCount,deadline:cache.expires,reserve:0.06)
                : Double(budget.wireRate)
            lock.unlock()
            pacer.waitForSlot(bytes:packet.count,rate:rate,lightweight:true)
            lock.lock()
            defer { lock.unlock() }
            let t = now
            guard canRepair(frame,at:t) else { return }
            pacer.woke(at:t,bytes:packet.count,rate:rate)
            guard write(packet) else {
                repairCache?.release(indices[offset...])
                return
            }
            repairCache?.sent(index)
            totalBytes += packet.count
            repairedPackets += 1
        }
    }

    // Caller holds lock and checks the original session and send deadlines.
    private func write(_ packet: Data) -> Bool {
        var sa = target.socketAddress
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let sent = withUnsafePointer(to:&sa) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { addr in
                packet.withUnsafeBytes { Darwin.sendto(fd,$0.baseAddress,packet.count,0,addr,size) == packet.count }
            }
        }
        if sent && lightweight {
            pacer.chargeRelay(at:now,bytes:packet.count,ceiling:budget.relayCeiling)
        }
        return sent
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

    func predictionSample() -> PredictionTiming.Sample {
        lock.withLock { predictionTiming.sample() }
    }

    func admissionSample() -> (Int,Int,Int,Int,Int,Int) {
        lock.withLock { admission.sample(at:now) }
    }

    func repairSample() -> (unsent:Int,duplicates:Int,reserved:Int,waitMS:Int,requests:Int,packets:Int) {
        lock.lock(); defer { lock.unlock() }
        defer {
            unsent = 0; duplicates = 0; reserved = 0; repairWaitMS = 0
            predictionRequests = 0; predictionPackets = 0
        }
        return (unsent,duplicates,reserved,repairWaitMS,predictionRequests,predictionPackets)
    }

    func keySample() -> (Int,Int,Int,Int,Int,Int) { lock.withLock { window.keySample() } }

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
        let busy = active && (reserved == 0 || !pending.isEmpty || sendingPrediction == 0)
        if lightweight && (busy || window.rejectsEncoded(admittedLimit:reserved) || (window.requiresKey && !idr)) {
            drops += 1
            let retry = !active && !window.blocked && window.requiresKey && !refreshRequested
            if retry { refreshRequested = true }
            lock.unlock()
            if retry { needKey() }
            return
        }
        if idr {
            refreshRequested = false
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
            // Reserve the entire train for overlap independently of caching.
            let prediction = lightweight && !item.idr && budget.fast
            let parts = (item.bytes.count+VideoWire.payload-1)/VideoWire.payload
            // On a complete path the Pad can decode before parity.
            let wide = prediction && requestedFast && parts > 24
            let cachePrediction = prediction && parts <= PredictionRepair.maxParts
            sendingPrediction = prediction ? remaining : 0
            // Striped transmission visits 0,8,16,1... The mask refers to
            // logical indices, so appending in send order would replay a
            // different fragment. Empty slots disqualify incomplete sets.
            var dataPackets = [Data](repeating:Data(),count:cachePrediction ? parts : 0)
            if item.idr { clearPredictions() }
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
            let baseRate = lightweight
                ? VideoPacer.relayRate(bytes:remaining,idr:item.idr,large:largeKey,ordered:ordered,pace:pace)
                : VideoPacer.rate(size:item.bytes.count,idr:item.idr,bitrate:bitrate)
            let headroom = prediction && requestedFast &&
                budget.hasHeadroom(at:started,outstanding:window.bytes,amount:remaining)
            let rate = headroom
                ? pacer.shortGapRate(at:started,bytes:remaining,base:baseRate,delivery:budget.delivery.bps,
                                     relayCeiling:budget.relayCeiling,
                                     largePrediction:wide && budget.wireRate == budget.relayCeiling)
                : baseRate
            let split = wide ? VideoPacer.PredictionSplit(
                budget:budget,headroom:headroom,
                repairPending:urgentRepair != nil || (repairCache?.queuedCount ?? 0) > 0 ||
                    predictions.repairPending(at:started),
                parts:parts,payload:item.bytes.count,wireBytes:remaining,base:baseRate) : nil
            if lightweight && item.idr {
                largestKey = max(largestKey,remaining)
                if rate > Double(budget.wireRate) { oversizedKeys += 1 }
            }
            sendingUntil = pacer.finish(at:started,bytes:remaining,rate:rate,split:split)
            lock.unlock()
            var amount = 0
            let lifetime = ordered ? (item.idr ? 0.32 : 0.14) : (item.idr ? 0.138 : 0.067)
            let deadline = item.created + (largeKey ? 0.86 : lifetime)
            var sentAllData = false
            var expiredPrediction = false
            var interleaved = false
            let success = wire.fragments(item.bytes,id:id,keyframe:item.idr,width:item.width,height:item.height,
                                         includeParity:parityEnabled,widePrediction:wide) {
                packet,index,parity in
                remaining -= packet.count
                let packetRate = parity ? (split?.parityRate ?? rate) : (split?.dataRate ?? rate)
                self.pacer.waitForSlot(bytes:packet.count,rate:packetRate,lightweight:self.lightweight)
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
                var repair: UrgentRepair?
                self.lock.lock()
                defer {
                    self.lock.unlock()
                    if let repair { self.sendPrediction(repair.frame,repair.indices,deadline:repair.deadline) }
                }
                let time = self.now
                guard !self.stopped, time < self.until,
                      !largeKey || self.budget.permitsRepair(at:time) else { return false }
                guard time < deadline else {
                    expiredPrediction = prediction && self.requestedFast && !sentAllData
                    return false
                }
                self.pacer.woke(at:time,bytes:packet.count,rate:packetRate)
                self.sendingUntil = self.pacer.finish(at:time,bytes:remaining,rate:rate,split:split)
                guard self.write(packet) else { return false }
                amount += packet.count
                if largeKey && !parity { self.repairCache?.save(packet,index:index) }
                if cachePrediction && !parity { dataPackets[index] = packet }
                // A receiver can present immediately after the last data
                // packet, while the optional final parity packet is paced.
                // Publish readiness under the send lock before a tap arrives.
                if !parity && (index+1)*VideoWire.payload >= item.bytes.count {
                    self.completePictureSent = true
                    sentAllData = true
                    let written = self.now
                    if self.lightweight { self.tail = (frame,written,amount,item.idr,largeKey) }
                    if prediction {
                        self.predictionTiming.completed(parts:parts,payload:item.bytes.count,wireBytes:amount+remaining,
                                                        elapsed:written-started,extended:wide,
                                                        pace:pace,base:baseRate,rate:rate,split:split)
                    }
                } else if parity {
                    self.tail?.bytes = amount
                }
                if prediction, !sentAllData, !interleaved, let job = self.urgentRepair,
                   self.requestedFast, self.pending.isEmpty, job.frame < frame,
                   job.frame > self.window.acknowledged,
                   let cost = self.budget.repairSlots(at:time,packets:job.indices.count,expires:job.deadline,
                                                     finish:self.sendingUntil,deadline:min(deadline,self.until)) {
                    self.sendingUntil += cost
                    self.urgentRepair = nil
                    interleaved = true
                    repair = job
                }
                return true
            }
            lock.lock()
            sendingUntil = 0
            sendingPrediction = 0
            totalBytes += amount
            if lightweight { packetSeconds += now-started }
            // A late optional parity tail cannot invalidate a complete picture.
            if !stopped && (success || (lightweight && sentAllData)) {
                completePictureSent = true
                sentAt = now
                if lightweight {
                    // An ACK during parity already released this frame. Charge
                    // the actual tail to totalBytes, never reopen its window.
                    if lastSent != frame {
                        lastDataAt = tail?.written ?? sentAt
                        // An oversized frame contributes no packets, but
                        // still ages older entries out of the reorder window.
                        if prediction && requestedFast {
                            predictions.remember(frame,packets:dataPackets,at:sentAt)
                        }
                        window.sent(frame,bytes:amount,key:item.idr,at:sentAt,largeKey:largeKey)
                    }
                    if !item.idr { window.pace(start:item.created,end:sentAt,amount:amount,bitrate:bitrate) }
                }
                lastSent = frame
                sentIDs[Int(frame % 512)] = frame
                frames += 1
                resolution = "\(item.width)×\(item.height)"
            } else if !stopped {
                drops += 1
                repairCache = nil
                clearPredictions()
                if lightweight { window.failed(at:now,expiredPrediction:expiredPrediction) }
                if !pending.contains(where: { $0.idr }) {
                    drops += pending.count
                    pending.removeAll(keepingCapacity:true)
                    waitingForKey = true
                }
            }
            tail = nil
            let end = now
            let recover = prediction && requestedFast && !stopped && end < until &&
                budget.permitsRepair(at:end) && budget.wait(at:end,queued:false,sendingUntil:0) == 0 &&
                !pending.contains(where:{ $0.idr }) && window.recoverAfterSend(at:end)
            if recover {
                drops += pending.count
                pending.removeAll(keepingCapacity:true)
                waitingForKey = true
                refreshRequested = true
                clearPredictions()
                repairCache = nil
            }
            let retry = recover || (!lightweight && !success && !stopped && waitingForKey)
            active = !stopped && !pending.isEmpty
            let more = active
            lock.unlock()
            if retry { needKey() }
            if !more { return }
            // Yield the relay writer to queued repairs even when encodes
            // overlap the send. LAN still drains its short queue in order.
            if lightweight {
                queue.async { [weak self] in self?.drain() }
                return
            }
        }
    }
}
