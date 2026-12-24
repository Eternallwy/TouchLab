import Foundation
import ScreenCaptureKit
import CoreGraphics
import VideoToolbox

private struct DeskVideoError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func videoCheck(_ code: OSStatus, _ what: String) throws {
    if code != noErr { throw DeskVideoError("\(what)失败（\(code)）") }
}

// Convert the VideoToolbox AVCC length prefixes in place. Always send the
// parameter sets with each IDR so a newly selected display can start unaided.
enum DeskAnnexB {
    static func read(_ sample: CMSampleBuffer) throws -> (data: Data, idr: Bool) {
        guard sample.isValid, sample.dataReadiness == .ready,
              let format = sample.formatDescription, format.mediaSubType.rawValue == kCMVideoCodecType_H264,
              let block = sample.dataBuffer else { throw DeskVideoError("无效的 H.264 编码帧") }
        var size = 0, count = 0, prefix: Int32 = 0
        try videoCheck(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
            parameterSetIndex:0,parameterSetPointerOut:nil,parameterSetSizeOut:nil,
            parameterSetCountOut:&count,nalUnitHeaderLengthOut:&prefix),"读取 H.264 参数")
        guard prefix == 4, (2...16).contains(count) else { throw DeskVideoError("编码器返回了未知的 H.264 格式") }
        let n = CMBlockBufferGetDataLength(block)
        guard n >= 5, n < 16_777_216 else { throw DeskVideoError("编码帧大小异常") }
        var bytes = Data(count:n)
        var idr = false
        try bytes.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            try videoCheck(CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n,destination:p.baseAddress!),"复制视频帧")
            var i = 0
            while i < n {
                guard n-i >= 5 else { throw DeskVideoError("H.264 数据单元不完整") }
                let length = Int(UInt32(bigEndian:p.loadUnaligned(fromByteOffset:i,as:UInt32.self)))
                guard length > 0, length <= n-i-4 else { throw DeskVideoError("H.264 数据单元长度无效") }
                if p[i+4] & 31 == 5 { idr = true }
                p[i] = 0; p[i+1] = 0; p[i+2] = 0; p[i+3] = 1
                i += 4 + length
            }
        }
        guard idr else { return (bytes,false) }
        var packet = Data()
        packet.reserveCapacity(n+256)
        for i in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            try videoCheck(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                parameterSetIndex:i,parameterSetPointerOut:&pointer,parameterSetSizeOut:&size,
                parameterSetCountOut:nil,nalUnitHeaderLengthOut:nil),"读取 H.264 参数集")
            guard let pointer, size > 0, size < 65536 else { throw DeskVideoError("H.264 参数集无效") }
            packet.append(contentsOf:[0,0,0,1])
            packet.append(pointer,count:size)
        }
        packet.append(bytes)
        return (packet,true)
    }
}

// Use an absolute deadline for moving content. A late callback should not
// shift every subsequent deadline, nor should it earn a burst of old frames.
struct DeskCadence {
    static let fps: Int32 = 120
    static let tick = 1.0 / Double(fps)
    let rate: Int32
    // Periodic full-screen refreshes can fill the relay with a single
    // large IDR. Loss, display changes and explicit refresh still force it.
    let keyInterval: Int
    private var next: TimeInterval?
    private var predictionTicks: Int64?

    init(lightweight: Bool = false, hz: Int? = nil) {
        if let hz, hz > 0 { rate = Int32(min(hz,Int(Self.fps))) }
        else { rate = Self.fps }
        keyInterval = (lightweight ? 60 : 10) * Int(rate)
    }

    func wait(at now: TimeInterval) -> TimeInterval {
        guard let next, next-now > 0.0002 else { return 0 }
        return next-now
    }

    mutating func submitted(at now: TimeInterval) {
        let deadline = next ?? now
        // At most 3 ms of phase correction. Restart immediately after idle.
        let interval = 1.0 / Double(rate)
        let base = now-deadline >= interval ? now : max(deadline,now-0.003)
        next = base + interval
    }

    // Only the Annex B access unit leaves VT. The transport timestamp is
    // sampled independently in VideoWire. Do not bank hundreds of ms of
    // encoder bitrate while a relay ACK or a static screen holds capture.
    mutating func encoderPTS(previous: Int64, elapsed: TimeInterval, now: TimeInterval,
                             relay: Bool, fastPrediction: Bool = false) -> Int64 {
        guard relay, previous > 0 else {
            predictionTicks = nil
            return max(previous+1,Int64(now*90_000))
        }
        let limit = 90_000 / Int64(min(60,rate))
        let ticks = max(1,min(limit,Int64(elapsed*90_000)))
        guard fastPrediction, rate >= 90, elapsed > 0, elapsed < 0.1 else {
            predictionTicks = nil
            return previous + ticks
        }
        // A missed refresh can double both the displacement and the bit
        // allowance for the same P picture. Smooth only VT's rate-control
        // clock, after clipping idle credit. Never hold a surface for this.
        let step = ((predictionTicks ?? ticks)*7 + ticks + 4)/8
        predictionTicks = step
        return previous + step
    }
}

// One latest surface and at most one scheduled handoff. The screen callback
// never waits for a VT submission, a rate change, or Annex B conversion.
final class LatestSurface<T> {
    typealias Entry = (surface:T, arrived:TimeInterval)
    private let lock = NSLock()
    private var pending: Entry?
    private var stopped = false

    func offer(_ surface: T, at time: TimeInterval) -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            let schedule = pending == nil
            pending = (surface,time)
            return schedule
        }
    }

    func take() -> Entry? {
        lock.withLock {
            defer { pending = nil }
            return pending
        }
    }

    func stop() {
        lock.withLock { stopped = true; pending = nil }
    }
}

// Snapshot from the UI without synchronously dispatching to the capture queue.
// Only aggregate counters leave this object. No surface or per-frame timestamp.
final class CaptureCounts {
    struct Gaps {
        var peakMS = 0, atLeast50 = 0, atLeast250 = 0

        mutating func record(_ seconds: TimeInterval) {
            peakMS = max(peakMS,Int(seconds*1000))
            if seconds >= 0.050 { atLeast50 += 1 }
            if seconds >= 0.250 { atLeast250 += 1 }
        }
    }

    struct Snapshot {
        var images = 0, attempts = 0, dropped = 0, peakMS = 0
        var parallel = 0, depth = 0, reordered = 0, held = 0, outputMS = 0, outputs = 0
        var capture = Gaps(), encode = Gaps()
        var source = Gaps()
        var incoming = 0, superseded = 0, idle = 0, queueMS = 0, sourceMS = 0
        var callbackGapMS = 0, idleGaps = 0, ptsGaps = 0
        var lookaheadMisses = 0, lookaheadRetries = 0, lookaheadRecovered = 0
        var replacedVT = 0, replacedOther = 0, newestMS = 0
        var callbacks = 0
        var callbackSeconds: TimeInterval = 0, cadenceSeconds: TimeInterval = 0
    }

    private let lock = NSLock()
    private var interval = Snapshot()
    private var lastImage: TimeInterval?, lastAttempt: TimeInterval?
    private var fresh = false
    private var lastIncoming: TimeInterval?, lastSource: TimeInterval?
    private var lastNotice: TimeInterval?
    private var idleSinceImage = false

    // Both idle and image notifications run on intake. Retain anchors
    // across reporting intervals so a long gap is attributed exactly once.
    private func notice(at t: TimeInterval) {
        if let lastNotice { interval.callbackGapMS = max(interval.callbackGapMS,Int((t-lastNotice)*1000)) }
        lastNotice = t
    }

    func incoming(at t: TimeInterval, pts: TimeInterval, replaced: Bool) {
        lock.withLock {
            notice(at:t)
            if let previous = lastIncoming {
                interval.source.record(t-previous)
                if idleSinceImage && t-previous >= 0.050 { interval.idleGaps += 1 }
            }
            idleSinceImage = false
            lastIncoming = t
            if pts.isFinite {
                if let previous = lastSource, pts >= previous {
                    interval.sourceMS = max(interval.sourceMS,Int(min(60,pts-previous)*1000))
                    if pts-previous >= 0.050 { interval.ptsGaps += 1 }
                }
                lastSource = pts
            } else { lastSource = nil }
            interval.incoming += 1
            if replaced { interval.superseded += 1 }
        }
    }

    func idle(at t: TimeInterval) {
        lock.withLock {
            notice(at:t)
            idleSinceImage = true
            interval.idle += 1
        }
    }
    func lookaheadMiss() { lock.withLock { interval.lookaheadMisses += 1 } }
    func lookaheadRetry() { lock.withLock { interval.lookaheadRetries += 1 } }
    func lookaheadRecovered() { lock.withLock { interval.lookaheadRecovered += 1 } }
    func dequeued(after t: TimeInterval) {
        lock.withLock { interval.queueMS = max(interval.queueMS,Int(t*1000)) }
    }

    func image(at t: TimeInterval, encoding: Bool) {
        lock.withLock {
            if let lastImage { interval.capture.record(t-lastImage) }
            if fresh {
                if encoding { interval.replacedVT += 1 }
                else { interval.replacedOther += 1 }
            }
            lastImage = t
            fresh = true
            interval.images += 1
        }
    }

    func attempt(at t: TimeInterval, depth: Int = 1) {
        lock.withLock {
            interval.depth = max(interval.depth,depth)
            if depth == 2 { interval.parallel += 1 }
            if let lastAttempt { interval.encode.record(t-lastAttempt) }
            // A repeated IDR of a static screen has no new surface to age.
            if fresh, let lastImage { interval.newestMS = max(interval.newestMS,Int((t-lastImage)*1000)) }
            lastAttempt = t
            fresh = false
            interval.attempts += 1
        }
    }

    func reordered() { lock.withLock { interval.reordered += 1 } }
    func output(waited: TimeInterval, held: Bool) {
        lock.withLock {
            interval.outputs += 1
            if held { interval.held += 1 }
            interval.outputMS = max(interval.outputMS,Int(waited*1000))
        }
    }

    func cadence(waited seconds: TimeInterval) {
        lock.withLock { interval.cadenceSeconds += max(0,seconds) }
    }

    func callback(after elapsed:TimeInterval, dropped:Bool) {
        lock.withLock {
            if dropped { interval.dropped += 1 }
            interval.peakMS = max(interval.peakMS,Int(elapsed*1000))
            interval.callbacks += 1
            interval.callbackSeconds += max(0,elapsed)
        }
    }

    func sample() -> Snapshot {
        lock.withLock {
            // Count a gap once, when its second event arrives, even across samples.
            defer { interval = Snapshot() }
            return interval
        }
    }
}

// Soft IDR budget only. VideoToolbox may overshoot, especially for text.
// Preserve the complete access unit and adjust the next refresh instead.
struct RelayKeyBudget {
    private var previous: (size: Int, rate: Int)?
    private var ramp: (rate: Int, left: Int)?

    // VT's average alone can overshoot by an order of magnitude when the
    // desktop scrolls farther than the hardware motion search can follow.
    // Keep room for a full-sized IDR even on the lowest UDP target.
    static func burstBytes(rate: Int) -> Int { max(256_000,rate/4) }

    static func payload(rate: Int, fast: Bool) -> Int {
        // 120 ms on the wire. Reserve 25% for parity, tags and packet headers.
        let wire = min(fast ? 120_000 : 40_000,max(24_000,rate*120/8000))
        return wire*3/4
    }

    func request(rate: Int, fast: Bool, pixels: Int) -> Int {
        let bytes = Self.payload(rate:rate,fast:fast)
        let floor = max(400_000,rate/4)
        if let previous {
            // Avoid chasing a simple scene or carrying a strong reduction
            // from a previous screenful of text into a small refresh.
            if previous.size <= bytes*3/4 { return rate }
            let estimate = previous.rate*bytes/previous.size
            return min(rate,max(floor,estimate))
        }
        // No IDR size history yet. On a large canvas start with a generous
        // 250 ms estimate and tune it after the first actual access unit.
        guard pixels > bytes*16 else { return rate }
        return min(rate,max(floor,bytes*32))
    }

    mutating func record(size: Int, rate: Int, target: Int, fast: Bool) {
        guard size > 0 else { return }
        previous = (size,rate)
        // An immediate jump back to the full rate can put all the saved
        // bytes into the first prediction. Only ramp after an oversized IDR.
        ramp = size > Self.payload(rate:target,fast:fast) && rate < target ? (rate,7) : nil
    }

    mutating func interRate(target: Int) -> Int {
        guard let step = ramp, step.left > 0, step.rate < target else {
            ramp = nil
            return target
        }
        ramp = (step.rate + step.rate/4,step.left-1)
        return step.rate
    }
}

// One H.264 session, one reference chain. A second prediction can use the
// hardware while the first is in flight. Only the head owns a sender grant.
struct DeskEncodeQueue {
    enum Result {
        case dropped
        case unit(Data, Bool)
    }
    struct Frame {
        let pts: Int64
        let submitted: TimeInterval
        let requestedKey, fast, speculative: Bool
        let target, rate: Int
        var result: Result?
        var completed: TimeInterval = 0
        var held = false
        var recheckScheduled = false
        var rechecks = 0
    }
    // Probe the writer as it picks up a queued P, then across a short
    // packet tail. Never poll beyond the third check for this head.
    static let recheckDelays: [TimeInterval] = [0.0005,0.0015,0.003]
    struct Recheck {
        let pts: Int64
        let attempt: Int
        let delay: TimeInterval
    }
    private(set) var frames = [Frame]()
    var canOverlap: Bool {
        frames.count == 1 && frames[0].fast && !frames[0].requestedKey && frames[0].result == nil
    }
    // The first slot can also contain a completed P awaiting its own grant.
    // Keep this separate from canOverlap so its handoff timer remains the
    // only retry, and charge the actual picture size before using slot two.
    var heldPredictionBytes: Int? {
        guard frames.count == 1, let head = frames.first, head.held, head.fast,
              head.speculative, !head.requestedKey,
              case let .unit(data,false)? = head.result, !data.isEmpty else { return nil }
        return data.count
    }
    mutating func scheduleRecheck(after minimum: TimeInterval = 0) -> Recheck? {
        guard canOverlap, !frames[0].recheckScheduled,
              frames[0].rechecks < Self.recheckDelays.count else { return nil }
        let i = frames[0].rechecks
        frames[0].recheckScheduled = true
        return Recheck(pts:frames[0].pts,attempt:i,delay:max(minimum,Self.recheckDelays[i]))
    }
    mutating func takeRecheck(_ check: Recheck) -> Bool {
        guard canOverlap, frames[0].pts == check.pts, frames[0].recheckScheduled,
              frames[0].rechecks == check.attempt else { return false }
        frames[0].recheckScheduled = false
        frames[0].rechecks += 1
        return true
    }
    mutating func append(_ frame: Frame) {
        precondition(frames.isEmpty ? !frame.speculative :
            (canOverlap || heldPredictionBytes != nil) && frame.speculative && frame.fast &&
            !frame.requestedKey && frame.pts > frames[0].pts)
        frames.append(frame)
    }
    mutating func finish(_ pts: Int64, _ result: Result, at t: TimeInterval) {
        guard let i = frames.firstIndex(where:{ $0.pts == pts }), frames[i].result == nil else { return }
        frames[i].result = result
        frames[i].completed = t
    }
    mutating func hold() { frames[0].held = true }
    mutating func remove() { frames.removeFirst() }
}

// Confined to the capture queue. New raw surfaces can supersede each other,
// but a completed prediction must be handed off in submission order.
final class DeskH264 {
    typealias Output = (Data,Bool,Int,Int) -> Void
    typealias Limit = () -> (wait: TimeInterval, bitrate: Int, fast: Bool)
    private let queue: DispatchQueue
    private let width, height: Int
    private let output: Output
    private let failure: (String) -> Void
    private var encoder: VTCompressionSession?
    private(set) var bitrate: Int
    private(set) var encoderRate: Int
    private var keyBudget: RelayKeyBudget?
    private var lookahead: ((Int) -> Int?)?
    private var handoff: Limit?
    private var burstLimit = 0
    private var canLimitBursts = true
    private var limit: Limit?
    private var latest: CVPixelBuffer?
    private var dirty = false
    private var force = true
    private var flight = DeskEncodeQueue()
    // Count encoded pictures, not wall time. The first small change after
    // an idle desktop should not pay for a new full-screen IDR.
    private var picturesSinceIDR = 0
    private var lastAttempt: TimeInterval = -100
    private var submitTime: TimeInterval = -100
    private var lastPTS: Int64 = 0
    private var drops = 0
    private var retry: DispatchWorkItem?
    private var waitingForBudget = false
    private var cadence: DeskCadence
    private let bitrateRange: ClosedRange<Int>
    private let counts: CaptureCounts?
    private var clock: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(width: Int,height: Int,bitrate: Int,queue: DispatchQueue,lightweight: Bool = false,
         hz: Int? = nil, initialFast: Bool = false, limit: Limit? = nil,
         lookahead: ((Int) -> Int?)? = nil, handoff: Limit? = nil, counts: CaptureCounts? = nil,
         onFrame: @escaping Output,onError: @escaping (String)->Void) throws {
        self.counts = counts
        self.lookahead = lookahead
        self.handoff = handoff
        self.width = width
        self.height = height
        self.queue = queue
        output = onFrame
        failure = onError
        cadence = DeskCadence(lightweight:lightweight,hz:hz)
        bitrateRange = (lightweight ? 400_000 : 1_000_000)...64_000_000
        let target = min(bitrateRange.upperBound,max(bitrateRange.lowerBound,bitrate))
        self.bitrate = target
        encoderRate = target
        if lightweight && limit != nil { keyBudget = RelayKeyBudget() }
        self.limit = limit
        // Low-latency rate control dropped consecutive pictures at native
        // resolution and 120 Hz. Keep real-time hardware AVC without B frames.
        encoder = try makeSession(target,initialFast:initialFast)
    }

    private func makeSession(_ target: Int, initialFast: Bool) throws -> VTCompressionSession {
        let spec: [CFString:Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:true]
        var enc: VTCompressionSession?
        try videoCheck(VTCompressionSessionCreate(allocator:nil,width:Int32(width),height:Int32(height),
            codecType:kCMVideoCodecType_H264,encoderSpecification:spec as CFDictionary,
            imageBufferAttributes:nil,compressedDataAllocator:nil,outputCallback:nil,refcon:nil,
            compressionSessionOut:&enc),"启动 H.264 硬件编码")
        guard let enc else { throw DeskVideoError("没有可用的硬件编码器") }
        do {
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_RealTime,value:kCFBooleanTrue),"启用实时编码")
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_AllowFrameReordering,value:kCFBooleanFalse),"禁用帧重排")
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_ExpectedFrameRate,value:cadence.rate as NSNumber),"设置视频帧率")
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaximumRealTimeFrameRate,value:cadence.rate as NSNumber)
            // Also keep the fallback encoder from choosing a short default GOP.
            // The explicit counter below works when the property is unsupported.
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaxKeyFrameInterval,value:cadence.keyInterval as NSNumber)
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_AverageBitRate,value:target as NSNumber),"设置视频码率")
            if keyBudget != nil && initialFast {
                updateBurstLimit(enc,rate:target)
            }
            // Match the SDR capture settings, including when the decoder has
            // only the Annex B stream and no Core Video attachments.
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_ColorPrimaries,value:kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_TransferFunction,value:kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_YCbCrMatrix,value:kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaxFrameDelayCount,value:0 as NSNumber)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,value:kCFBooleanTrue)
            try videoCheck(VTCompressionSessionPrepareToEncodeFrames(enc),"准备视频编码")
            return enc
        } catch {
            VTCompressionSessionInvalidate(enc)
            throw error
        }
    }

    // Base this optional one-second cap on the transport target, never on
    // the short IDR ramp. Avoid reconfiguring VT on tiny feedback changes.
    private func updateBurstLimit(_ enc: VTCompressionSession, rate: Int) {
        let bytes = rate == 0 ? 0 : RelayKeyBudget.burstBytes(rate:rate)
        guard canLimitBursts, bytes != burstLimit,
              abs(bytes-burstLimit) >= burstLimit/5 else { return }
        let values = bytes == 0 ? [] : [bytes,1]
        if VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_DataRateLimits,value:values as CFArray) == noErr {
            burstLimit = bytes
        } else {
            if burstLimit != 0 {
                VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_DataRateLimits,value:[] as CFArray)
            }
            canLimitBursts = false
        }
    }

    deinit { if let encoder { VTCompressionSessionInvalidate(encoder) } }

    func stop() {
        retry?.cancel()
        retry = nil
        limit = nil
        lookahead = nil
        handoff = nil
        flight = DeskEncodeQueue()
        latest = nil
        guard let enc = encoder else { return }
        encoder = nil
        VTCompressionSessionInvalidate(enc)
    }

    func submit(_ buffer: CVPixelBuffer) {
        guard encoder != nil else { return }
        counts?.image(at:clock,encoding:flight.frames.contains { $0.result == nil })
        latest = buffer
        dirty = true
        pump()
    }

    func requestKeyframe() {
        force = true
        pump()
    }

    func checkTimeout() {
        if let oldest = flight.frames.first(where:{ $0.result == nil }), clock-oldest.submitted > 2 {
            fail("硬件编码超时，请重新开始回传。")
        }
    }

    private func fail(_ text: String) {
        guard encoder != nil else { return }
        stop()
        failure(text)
    }

    private func wake(after delay: TimeInterval, forBudget: Bool = false, cadenceStart: TimeInterval? = nil) {
        // A new frame can bypass a static IDR cooldown, but never a sender
        // budget. Replace the cooldown if the sender asks us to wait.
        if retry != nil && !forBudget { return }
        retry?.cancel()
        waitingForBudget = forBudget
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            self.waitingForBudget = false
            if let cadenceStart { self.counts?.cadence(waited:self.clock-cadenceStart) }
            self.pump()
        }
        retry = work
        queue.asyncAfter(deadline:.now()+delay,execute:work)
    }

    // The writer may finish a short tail before either VT or the desktop
    // calls us again. Retain neither a surface nor a grant. The current
    // surface and all feedback are checked again on every attempt.
    private func recheckLookahead(at t: TimeInterval) {
        guard let check = flight.scheduleRecheck(after:cadence.wait(at:t)) else { return }
        if check.attempt == 0 { counts?.lookaheadMiss() }
        queue.asyncAfter(deadline:.now()+check.delay) { [weak self] in
            guard let self, self.flight.takeRecheck(check), self.dirty, !self.force,
                  !self.waitingForBudget else { return }
            self.pump(rechecking:true)
        }
    }

    private func pump(rechecking: Bool = false) {
        guard let encoder, let image = latest else { return }
        let retryPending = waitingForBudget && flight.frames.first?.held == true
        let blocked = retryPending || !drainCompleted()
        let held = blocked ? flight.heldPredictionBytes : nil
        guard (!blocked && !waitingForBudget) || held != nil, dirty || force else { return }
        let t = clock
        let second = !flight.frames.isEmpty
        if second && ((!flight.canOverlap && held == nil) || force || picturesSinceIDR+1 >= cadence.keyInterval) { return }
        // Avoid an IDR storm on packet loss. A static desktop may emit no
        // further callbacks, so retry on our own timer using the latest frame.
        let untilKey = 0.10 - (t-lastAttempt)
        if force && untilKey > 0 && !dirty {
            wake(after:untilKey)
            return
        }
        var fast = false
        if second {
            // No second reservation in VideoSender. Take a read-only snapshot
            // now and revalidate at handoff, including after transport changes.
            guard handoff != nil, let lookahead else { return }
            if rechecking { counts?.lookaheadRetry() }
            guard let nextRate = lookahead(held ?? 0) else {
                if held == nil { recheckLookahead(at:t) }
                return
            }
            fast = true
            bitrate = min(bitrateRange.upperBound,max(bitrateRange.lowerBound,nextRate))
        } else if let budget = limit?() {
            if budget.wait > 0 {
                wake(after:min(0.25,max(0.00035,budget.wait)),forBudget:true)
                return
            }
            bitrate = min(bitrateRange.upperBound,max(bitrateRange.lowerBound,budget.bitrate))
            fast = budget.fast
        }
        let remaining = cadence.wait(at:t)
        if remaining > 0 {
            // Do not replace the independent handoff retry of a held P.
            if held != nil { return }
            // submit() continues to replace latest while this timer is armed.
            // If input stops, the final pending frame still gets its turn.
            wake(after:remaining,forBudget:true,cadenceStart:t)
            return
        }
        cadence.submitted(at:t)
        let key = (force || picturesSinceIDR >= cadence.keyInterval) && untilKey <= 0
        if key { lastAttempt = t; force = false }
        // The IDR rate ramp advances in submission order. Each frame retains
        // its own target for the eventual callback.
        updateBurstLimit(encoder,rate:fast && keyBudget != nil ? bitrate : 0)
        var target = (key ? keyBudget?.request(rate:bitrate,fast:fast,pixels:width*height)
                          : keyBudget?.interRate(target:bitrate)) ?? bitrate
        if target != encoderRate {
            var rc = VTSessionSetProperty(encoder,key:kVTCompressionPropertyKey_AverageBitRate,value:target as NSNumber)
            if rc != noErr && target != bitrate {
                keyBudget = nil
                target = bitrate
                rc = VTSessionSetProperty(encoder,key:kVTCompressionPropertyKey_AverageBitRate,value:target as NSNumber)
            }
            guard rc == noErr else { fail("调整视频码率失败（\(rc)）"); return }
            encoderRate = target
        }
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame:true] as CFDictionary : nil
        lastPTS = cadence.encoderPTS(previous:lastPTS,elapsed:t-submitTime,now:t,relay:keyBudget != nil,
                                     fastPrediction:fast && !key)
        let stamp = CMTime(value:lastPTS,timescale:90_000)
        let pts = lastPTS
        flight.append(.init(pts:pts,submitted:t,requestedKey:key,fast:fast,
                            speculative:second,target:bitrate,rate:encoderRate))
        dirty = false
        submitTime = t
        counts?.attempt(at:clock,depth:flight.frames.count)
        let rc = VTCompressionSessionEncodeFrame(encoder,imageBuffer:image,
            presentationTimeStamp:stamp,duration:CMTime(value:1,timescale:cadence.rate),
            frameProperties:options,infoFlagsOut:nil) { [weak self] status,flags,sample in
            self?.queue.async { [weak self] in
                self?.receive(status,flags,sample,pts)
            }
        }
        if rc != noErr { fail("提交视频帧失败（\(rc)）") }
        else if rechecking && second { counts?.lookaheadRecovered() }
    }

    private func receive(_ status: OSStatus,_ flags: VTEncodeInfoFlags,_ sample: CMSampleBuffer?,_ pts: Int64) {
        guard encoder != nil, let frame = flight.frames.first(where:{ $0.pts == pts }),
              frame.result == nil else { return }
        guard status == noErr else { fail("硬件编码失败（\(status)）"); return }
        let t = clock
        let dropped = flags.contains(.frameDropped) || sample == nil
        counts?.callback(after:t-frame.submitted,dropped:dropped)
        if flight.frames.first?.pts != pts { counts?.reordered() }
        do {
            if let sample, !dropped {
                let unit = try DeskAnnexB.read(sample)
                flight.finish(pts,.unit(unit.data,unit.idr),at:t)
            } else {
                flight.finish(pts,.dropped,at:t)
            }
            pump()
        } catch { fail(error.localizedDescription) }
    }

    private func drainCompleted() -> Bool {
        while let frame = flight.frames.first, let result = frame.result {
            switch result {
            case .dropped:
                flight.remove()
                drops += 1
                if drops >= 10 { fail("硬件编码连续丢帧，请重新开始回传。"); return false }
                force = force || frame.requestedKey
                if flight.frames.isEmpty && !dirty {
                    queue.asyncAfter(deadline:.now()+0.02) { [weak self] in
                        guard let self, self.encoder != nil, self.drops != 0,
                              self.submitTime == frame.submitted else { return }
                        self.dirty = true
                        self.pump()
                    }
                    return false
                }
            case let .unit(bytes,idr):
                if frame.speculative, let budget = handoff?(), budget.wait > 0 {
                    flight.hold()
                    wake(after:min(0.25,max(0.00035,budget.wait)),forBudget:true)
                    return false
                }
                flight.remove()
                drops = 0
                if idr {
                    picturesSinceIDR = 1
                    keyBudget?.record(size:bytes.count,rate:frame.rate,target:frame.target,fast:frame.fast)
                } else {
                    picturesSinceIDR += 1
                    if frame.requestedKey { force = true }
                }
                counts?.output(waited:clock-frame.completed,held:frame.held)
                output(bytes,idr,width,height)
            }
        }
        return true
    }
}

// One-shot stream. Only the lifecycle latch is shared between queues. stop()
// revokes output immediately, then tears down capture and VT off the UI thread.
final class DeskCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    typealias Viewport = (width: Int,height: Int,hz: Int)
    private let excludeHost: Bool
    private let id: CGDirectDisplayID
    private let lightweight: Bool
    private let viewport: Viewport?
    private let bitrate: Int
    private let limit: DeskH264.Limit?
    private let lookahead: ((Int) -> Int?)?
    private let handoff: DeskH264.Limit?
    private let initialFast: Bool
    let counts = CaptureCounts()
    private let frames: DeskH264.Output
    private let error: (String)->Void
    private let queue = DispatchQueue(label:"dev.leo.touchlab.capture",qos:.userInitiated)
    private let intake = DispatchQueue(label:"dev.leo.touchlab.screen",qos:.userInteractive)
    private let latest = LatestSurface<CVPixelBuffer>()
    private let latch = NSLock()
    private var started = false, closed = false
    private var active: Bool { latch.withLock { started && !closed } }
    private var stream: SCStream?
    private var codec: DeskH264?
    private var watchdog: DispatchSourceTimer?
    private var produced = false

    init(id: CGDirectDisplayID, excludeHost: Bool = false, bitrate: Int = 4_000_000, lightweight: Bool = false, initialFast: Bool = false,
         viewport: Viewport? = nil, limit: DeskH264.Limit? = nil, lookahead: ((Int) -> Int?)? = nil,
         handoff: DeskH264.Limit? = nil,
         onFrame: @escaping (Data,Bool,Int,Int)->Void,onError: @escaping (String)->Void) {
        self.id = id
        self.excludeHost = excludeHost
        self.initialFast = initialFast
        self.lookahead = lookahead
        self.handoff = handoff
        self.lightweight = lightweight
        self.viewport = viewport
        self.bitrate = bitrate
        self.limit = limit
        frames = onFrame
        error = onError
    }

    static func dimensions(_ width: Int,_ height: Int,viewport: Viewport? = nil) -> (Int,Int) {
        let w = max(width,2), h = max(height,2)
        // Fit the current orientation without cropping or upscaling. The
        // wire allows 4096 per axis; the NV12 hardware path needs even sizes.
        let maxW = max(2,min(w,4096,viewport?.width ?? w)) & ~1
        let maxH = max(2,min(h,4096,viewport?.height ?? h)) & ~1
        let scale = min(Double(maxW)/Double(w), Double(maxH)/Double(h))
        return (min(maxW,max(2,Int((Double(w)*scale/2).rounded())*2)),
                min(maxH,max(2,Int((Double(h)*scale/2).rounded())*2)))
    }

    func start() {
        guard latch.withLock({ () -> Bool in
            guard !started && !closed else { return false }
            started = true
            return true
        }) else { return }
        queue.async { [weak self] in
            guard let self, self.active else { return }
            guard CGPreflightScreenCaptureAccess() else {
                self.fail("请先允许当前触界版本录屏。"); return
            }
            let firstFrameDeadline = ProcessInfo.processInfo.systemUptime + 8
            let timer = DispatchSource.makeTimerSource(queue:self.queue)
            timer.schedule(deadline:.now()+0.25,repeating:0.25)
            timer.setEventHandler { [weak self] in
                guard let self, self.active else { return }
                if !self.produced && ProcessInfo.processInfo.systemUptime > firstFrameDeadline {
                    self.fail("未收到首帧，请核对录屏授权和显示器。")
                } else { self.codec?.checkTimeout() }
            }
            self.watchdog = timer
            timer.resume()
            SCShareableContent.getExcludingDesktopWindows(true,onScreenWindowsOnly:!self.excludeHost) { [weak self] content,err in
                self?.queue.async { [weak self] in
                    guard let self, self.active else { return }
                    guard let screen = content?.displays.first(where:{ $0.displayID == self.id }) else {
                        self.fail(err == nil ? "所选显示器已离线或不可采集。" : "无法读取显示器，请核对录屏授权。")
                        return
                    }
                    let host = content?.applications.filter { $0.processID == getpid() } ?? []
                    guard !self.excludeHost || !host.isEmpty else {
                        self.fail("无法排除触界的本地控制提示。")
                        return
                    }
                    self.open(screen,excluding:self.excludeHost ? host : [])
                }
            }
        }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.codec?.requestKeyframe()
        }
    }

    func stop() {
        guard retire() else { return }
        queue.async { self.dispose() }
    }

    private func retire() -> Bool {
        latch.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
    }

    private func fail(_ message: String) {
        guard retire() else { return }
        dispose()
        error(message)
    }

    private func dispose() {
        latest.stop()
        watchdog?.cancel()
        watchdog = nil
        if let stream {
            self.stream = nil
            try? stream.removeStreamOutput(self,type:.screen)
            stream.stopCapture(completionHandler:nil)
        }
        codec?.stop()
        codec = nil
    }

    private func open(_ screen: SCDisplay, excluding apps: [SCRunningApplication]) {
        let filter = apps.isEmpty ? SCContentFilter(display:screen,excludingWindows:[]) :
            SCContentFilter(display:screen,excludingApplications:apps,exceptingWindows:[])
        let scale = Double(filter.pointPixelScale)
        let w = Int((filter.contentRect.width * scale).rounded())
        let h = Int((filter.contentRect.height * scale).rounded())
        let (width,height) = Self.dimensions(w > 0 ? w : screen.width,h > 0 ? h : screen.height,viewport:viewport)
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.captureResolution = .best
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.itur_709
        // Let the display drive delivery. DeskCadence enforces the negotiated
        // encode rate. Never substitute idle duplicates for desktop updates.
        config.minimumFrameInterval = lightweight ? .zero :
            CMTime(value:1,timescale:DeskCadence(hz:viewport?.hz).rate * 2)
        // Two VT submissions, the newest surface, and room for the compositor.
        config.queueDepth = lightweight ? 6 : 4
        config.showsCursor = true
        config.capturesAudio = false
        config.captureMicrophone = false
        do {
            codec = try DeskH264(width:width,height:height,bitrate:bitrate,queue:queue,lightweight:lightweight,
                                 hz:viewport?.hz,initialFast:initialFast,limit:limit,lookahead:lookahead,handoff:handoff,
                                 counts:lightweight ? counts : nil,onFrame:{ [weak self] data,key,w,h in
                guard let self, self.active else { return }
                self.produced = true
                self.frames(data,key,w,h)
            },onError:{ [weak self] message in self?.fail(message) })
            guard active else { dispose(); return }
            let source = SCStream(filter:filter,configuration:config,delegate:self)
            try source.addStreamOutput(self,type:.screen,sampleHandlerQueue:intake)
            stream = source
            source.startCapture { [weak self,weak source] failure in
                guard let self, self.active else { source?.stopCapture(completionHandler:nil); return }
                if let failure {
                    let code = (failure as NSError).code
                    self.queue.async { self.fail("启动屏幕采集失败（\(code)），请核对录屏授权。") }
                }
            }
        } catch { fail((error as? DeskVideoError)?.errorDescription ?? "创建屏幕采集失败，请检查显示器。") }
    }

    func stream(_ stream: SCStream,didStopWithError error: Error) {
        let code = (error as NSError).code
        queue.async { [weak self] in self?.fail("屏幕采集已停止（\(code)）。") }
    }

    func stream(_ stream: SCStream,didOutputSampleBuffer sample: CMSampleBuffer,of type: SCStreamOutputType) {
        // A DeskCapture is single-use. Only the codec queue reads self.stream.
        guard type == .screen, active, sample.isValid,
              let status = (CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false)
                            as? [[SCStreamFrameInfo:Any]])?.first?[.status] as? Int else { return }
        switch status {
        case SCFrameStatus.complete.rawValue, SCFrameStatus.started.rawValue:
            // A motionless display can be idle immediately after its first
            // image. Some starts are notifications only and have no image.
            guard sample.dataReadiness == .ready, let buffer = sample.imageBuffer else { return }
            let t = ProcessInfo.processInfo.systemUptime
            let schedule = latest.offer(buffer,at:t)
            if lightweight { counts.incoming(at:t,pts:sample.presentationTimeStamp.seconds,replaced:!schedule) }
            guard schedule else { return }
            queue.async { [weak self] in
                guard let self, self.active, let image = self.latest.take() else { return }
                if self.lightweight { self.counts.dequeued(after:ProcessInfo.processInfo.systemUptime-image.arrived) }
                self.codec?.submit(image.surface)
            }
        case SCFrameStatus.idle.rawValue:
            if lightweight { counts.idle(at:ProcessInfo.processInfo.systemUptime) }
        case SCFrameStatus.blank.rawValue, SCFrameStatus.suspended.rawValue, SCFrameStatus.stopped.rawValue:
            guard retire() else { return }
            queue.async {
                self.dispose()
                self.error("屏幕当前不可采集，已停止回传。")
            }
        default: break
        }
    }
}
