import Foundation
import VideoToolbox

// Hardware integration test. Generates synthetic bars and glyphs. No SCStream
// is started, and no permissions, files or network access are needed to run it.
private func picture(_ width: Int,_ height: Int,_ index: Int, glyphs: Bool = false) -> CVPixelBuffer {
    var pixel: CVPixelBuffer?
    let props = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
    precondition(CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     props,&pixel) == noErr)
    let buffer = pixel!
    precondition(CVPixelBufferLockBaseAddress(buffer,[]) == noErr)
    defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
    for p in 0..<2 {
        let start = CVPixelBufferGetBaseAddressOfPlane(buffer,p)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer,p)
        memset(start,p == 0 ? 35 : 128,stride * CVPixelBufferGetHeightOfPlane(buffer,p))
        if p == 0 {
            if glyphs {
                let p = start.assumingMemoryBound(to:UInt8.self)
                for y in 0..<height/2 {
                    for x in 0..<width/2 {
                        let col = x/16, row = y/27
                        let bits = (col*23_413_459 + row*92_737) ^ (col*row)
                        let bit = ((y%27)/3*6 + (x%16)/2)%26
                        let ink = x%16 > 2 && x%16 < 14 && y%27 > 4 && y%27 < 22 && (bits>>bit)&1 == 1
                        p[y*stride+x] = ink ? 200 : 45
                    }
                }
                continue
            }
            let offset = (index*48) % (width-96)
            for y in 0..<height { memset(start + y*stride + offset,215,96) }
            // A textured patch makes the real IDR span several groups of
            // UDP fragments, exercising parity even on a simple test image.
            var state: UInt32 = 42
            let p = start.assumingMemoryBound(to:UInt8.self)
            for y in 32..<192 {
                for x in 32..<288 {
                    state = state &* 1664525 &+ 1013904223
                    p[y*stride+x] = 32 + UInt8(state >> 25)
                }
            }
        }
    }
    return buffer
}

private func nalUnits(_ bytes: Data) -> [UInt8] {
    var units = [UInt8]()
    let b = Array(bytes)
    precondition(b.count >= 5 && b.prefix(4) == [0,0,0,1])
    for i in 0..<(b.count-4) where b[i] == 0 && b[i+1] == 0 && b[i+2] == 0 && b[i+3] == 1 {
        units.append(b[i+4] & 31)
    }
    return units
}

private final class Sink {
    let signal = DispatchSemaphore(value:0)
    var frames = [Data](), keyframes = 0
    func receive(_ data: Data,_ key: Bool) {
        let units = nalUnits(data)
        precondition(key == units.contains(5))
        if key {
            precondition(units.prefix(2) == [7,8])
            keyframes += 1
        } else {
            precondition(keyframes > 0 && units.contains(1))
        }
        frames.append(data)
        signal.signal()
    }
    func wait() { precondition(signal.wait(timeout:.now()+3) == .success, "Encoder timed out") }
}

@main
struct DeskCaptureTest {
    static func testTwoFrameOrder() {
        func frame(_ i: Int64, key: Bool = false, fast: Bool = true, extra: Bool = false) -> DeskEncodeQueue.Frame {
            .init(pts:i,submitted:Double(i)*0.01,requestedKey:key,fast:fast,
                  speculative:extra,target:2_000_000,rate:1_800_000)
        }
        var q = DeskEncodeQueue()
        q.append(frame(1,key:true))
        precondition(!q.canOverlap && q.scheduleRecheck() == nil)
        q.remove()
        q.append(frame(2,fast:false))
        precondition(!q.canOverlap && q.scheduleRecheck() == nil)
        q.remove()
        for lost in [false,true] {
            q.append(frame(3))
            precondition(q.canOverlap)
            let pending = q.scheduleRecheck()!
            precondition(pending.pts == 3 && q.scheduleRecheck() == nil)
            q.append(frame(4,extra:true))
            precondition(!q.canOverlap && !q.takeRecheck(pending))
            q.finish(4,.unit(Data([4]),false),at:0.051)
            q.finish(4,.dropped,at:0.052)
            precondition(q.frames.first?.result == nil)
            q.finish(3,lost ? .dropped : .unit(Data([3]),false),at:0.053)
            if lost {
                guard case .dropped? = q.frames.first?.result else { fatalError("missing drop") }
            } else {
                guard case .unit(Data([3]),false)? = q.frames.first?.result else { fatalError("lost earlier P") }
            }
            q.remove()
            q.hold()
            precondition(!q.canOverlap && q.frames[0].held && q.frames[0].completed == 0.051)
            guard case .unit(Data([4]),false)? = q.frames.first?.result else { fatalError("lost later P") }
            q.remove()
            q.finish(4,.dropped,at:0.08)
            precondition(q.frames.isEmpty)
        }
        q.append(frame(5))
        let completed = q.scheduleRecheck()!
        q.finish(5,.unit(Data([5]),false),at:0.061)
        precondition(!q.takeRecheck(completed))
        q.remove()
        q.append(frame(6))
        let retired = q.scheduleRecheck(after:0.006)!
        precondition(retired.delay == 0.006 && !q.takeRecheck(completed))
        q = DeskEncodeQueue()
        precondition(!q.takeRecheck(retired))
        for result in [DeskEncodeQueue.Result.dropped, .unit(Data([1]),true), .unit(Data(),false)] {
            q.append(frame(7,extra:false))
            q.append(frame(8,extra:true))
            q.finish(8,result,at:0.09)
            q.remove()
            q.hold()
            precondition(q.heldPredictionBytes == nil)
            q.remove()
        }
        q.append(frame(9))
        q.append(frame(10,extra:true))
        q.remove()
        q.finish(10,.unit(Data([1,2,3]),false),at:0.11)
        precondition(q.heldPredictionBytes == nil)
        q.hold()
        precondition(q.heldPredictionBytes == 3 && !q.canOverlap && q.scheduleRecheck() == nil)
        q.append(frame(11,extra:true))
        q.finish(11,.unit(Data([4]),false),at:0.12)
        precondition(q.heldPredictionBytes == nil && !q.canOverlap && q.frames.first?.pts == 10)
        q.remove()
        precondition(q.frames.first?.pts == 11 && q.heldPredictionBytes == nil)
        q.hold()
        precondition(q.heldPredictionBytes == 1)
        print("PASS   双帧回调保序、重复与迟到回调、首帧丢弃、关键帧与回退隔离")
    }

    static func testTailRechecks() {
        // A writer clears at 0.4 or 4 ms, or stays blocked. No new raw
        // surface or VT callback arrives before the next 120 Hz tick.
        for (readyMS,expectedMS) in [(0.4,0.5),(1.9,2.0),(4.0,5.0),(9.0,0.0)] {
            var q = DeskEncodeQueue()
            q.append(.init(pts:1,submitted:0,requestedKey:false,fast:true,
                           speculative:false,target:6_384_000,rate:6_384_000))
            var elapsed = 0.0
            var admitted = 0.0
            while let check = q.scheduleRecheck() {
                precondition(q.scheduleRecheck() == nil && check.attempt < 3)
                elapsed += check.delay*1000
                precondition(q.takeRecheck(check) && !q.takeRecheck(check))
                if elapsed >= readyMS {
                    q.append(.init(pts:2,submitted:elapsed/1000,requestedKey:false,fast:true,
                                   speculative:true,target:6_384_000,rate:6_384_000))
                    admitted = elapsed
                }
            }
            precondition(admitted == expectedMS && elapsed <= 5 && q.frames.count <= 2)
        }
        print("PASS   有界预编复查、短尾提前放行与长尾停止轮询")
    }

    static func testKeyBudget() {
        var budget = RelayKeyBudget()
        let area = 2772*1800
        precondition(RelayKeyBudget.payload(rate:400_000,fast:false) == 18_000)
        precondition(RelayKeyBudget.payload(rate:4_000_000,fast:true) == 45_000)
        precondition(RelayKeyBudget.payload(rate:8_000_000,fast:false) == 30_000)
        precondition(RelayKeyBudget.payload(rate:24_000_000,fast:true) == 90_000)
        let first = budget.request(rate:8_000_000,fast:true,pixels:area)
        precondition(first == 2_880_000)
        precondition(budget.request(rate:8_000_000,fast:true,pixels:640*480) == 8_000_000)
        budget.record(size:341_000,rate:first,target:8_000_000,fast:true)
        precondition(budget.request(rate:8_000_000,fast:true,pixels:area) == 2_000_000)
        precondition(budget.request(rate:650_000,fast:false,pixels:area) == 400_000)
        precondition(budget.interRate(target:8_000_000) == first)
        precondition(budget.interRate(target:8_000_000) == first*5/4)
        precondition(budget.interRate(target:1_600_000) == 1_600_000)
        budget.record(size:8_000,rate:400_000,target:1_600_000,fast:true)
        precondition(budget.interRate(target:1_600_000) == 1_600_000)
        precondition(budget.request(rate:8_000_000,fast:true,pixels:area) == 8_000_000)
        print("PASS   IDR soft budget, packet overhead, oversized and simple refreshes")
    }

    static func testRelayKeys(_ w: Int,_ h: Int) throws {
        let queue = DispatchQueue(label:"dev.leo.touchlab.idr")
        let image = picture(w,h,0,glyphs:true)
        let rate = 8_000_000
        for adaptive in [false,true] {
            let sink = Sink()
            let limit: DeskH264.Limit? = adaptive ? { (0,rate,true) } : nil
            let enc = try queue.sync {
                try DeskH264(width:w,height:h,bitrate:rate,queue:queue,lightweight:true,initialFast:true,limit:limit,
                    onFrame:{ data,key,x,y in
                        precondition(x == w && y == h)
                        sink.receive(data,key)
                    },onError:{ fatalError($0) })
            }
            queue.sync { enc.submit(image) }
            sink.wait()
            let first = queue.sync { enc.encoderRate }
            precondition(adaptive ? first < rate : first == rate)
            for _ in 0..<8 {
                queue.sync { enc.submit(image) }
                sink.wait()
            }
            precondition(queue.sync { enc.encoderRate == rate && enc.bitrate == rate })
            queue.sync { enc.requestKeyframe() }
            sink.wait()
            queue.sync {
                precondition(sink.frames.count == 10 && sink.keyframes == 2)
                print("PASS   synthetic glyphs \(w)×\(h), adaptive \(adaptive), IDR/8P/IDR bytes \(sink.frames.map(\.count))")
                enc.stop()
            }
        }
    }

    // Compare identical inputs with a short wait and a stalled relay.
    // Exact byte counts depend on the hardware and macOS revision.
    static func testPausedRelay(_ w: Int, _ h: Int) throws {
        let queue = DispatchQueue(label:"dev.leo.touchlab.paused")
        let image = picture(w,h,0,glyphs:true)
        let rate = 840_000
        for gap in [0.10,0.73,1.25] {
            let sink = Sink()
            let enc = try queue.sync {
                try DeskH264(width:w,height:h,bitrate:rate,queue:queue,lightweight:true,
                    initialFast:true,limit:{ (0,rate,true) },
                    onFrame:{ data,key,_,_ in sink.receive(data,key) },
                    onError:{ fatalError($0) })
            }
            for i in 0..<13 {
                if i%4 == 1 { Thread.sleep(forTimeInterval:gap) }
                queue.sync { enc.submit(image) }
                sink.wait()
            }
            queue.sync {
                precondition(sink.frames.count == 13 && sink.keyframes >= 1)
                let bytes = sink.frames.dropFirst().reduce(0) { $0+$1.count }
                print("Relay pause \(gap) s · \(sink.keyframes) IDR · subsequent 12 frames \(bytes) bytes")
                enc.stop()
            }
        }
    }

    static func testCaptureCounts() {
        let latest = LatestSurface<Int>()
        precondition(latest.offer(10,at:0))
        for i in 11...220 { precondition(!latest.offer(i,at:Double(i))) }
        let entry = latest.take()
        precondition(entry?.surface == 220 && entry?.arrived == 220 && latest.take() == nil)
        precondition(latest.offer(221,at:221))
        latest.stop()
        precondition(latest.take() == nil && !latest.offer(222,at:222))
        let counts = CaptureCounts()
        counts.incoming(at:1,pts:9,replaced:false)
        counts.idle(at:1.0625)
        counts.incoming(at:1.125,pts:9.0625,replaced:true)
        counts.dequeued(after:0.004)
        let intake = counts.sample()
        precondition(intake.source.peakMS == 125 && intake.sourceMS == 62 && intake.idle == 1)
        precondition(intake.callbackGapMS == 62 && intake.idleGaps == 1 && intake.ptsGaps == 1)
        precondition(intake.queueMS == 4 && intake.incoming == 2 && intake.superseded == 1)
        counts.incoming(at:1.25,pts:.nan,replaced:false)
        let fresh = counts.sample()
        precondition(fresh.sourceMS == 0 && fresh.source.peakMS == 125 && fresh.incoming == 1)
        precondition(fresh.callbackGapMS == 125 && fresh.idleGaps == 0 && fresh.ptsGaps == 0)
        counts.idle(at:1.28125)
        counts.lookaheadMiss()
        let pending = counts.sample()
        precondition(pending.idle == 1 && pending.idleGaps == 0 && pending.lookaheadMisses == 1)
        counts.incoming(at:1.3125,pts:22,replaced:false)
        counts.lookaheadRetry()
        counts.lookaheadRecovered()
        let resumed = counts.sample()
        precondition(resumed.idleGaps == 1 && resumed.callbackGapMS == 31 && resumed.ptsGaps == 0)
        precondition(resumed.lookaheadMisses == 0 && resumed.lookaheadRetries == 1 && resumed.lookaheadRecovered == 1)
        counts.image(at:0,encoding:false)
        counts.attempt(at:0)
        counts.image(at:0.03125,encoding:true)
        counts.image(at:0.125,encoding:true)
        counts.callback(after:0.0127,dropped:true)
        let first = counts.sample()
        precondition(first.images == 3 && first.attempts == 1 && first.dropped == 1 && first.peakMS == 12)
        precondition(first.capture.peakMS == 93 && first.capture.atLeast50 == 1 && first.capture.atLeast250 == 0)
        precondition(first.replacedVT == 1 && first.replacedOther == 0 && first.encode.peakMS == 0)

        // A pending surface, and both clocks, survive a quiet sample.
        let quiet = counts.sample()
        precondition(quiet.images == 0 && quiet.attempts == 0 && quiet.dropped == 0 && quiet.peakMS == 0)
        precondition(quiet.capture.peakMS == 0 && quiet.callbacks == 0 && quiet.replacedVT == 0)
        counts.image(at:0.375,encoding:false)
        counts.cadence(waited:0.03125)
        counts.attempt(at:0.40625)
        counts.callback(after:0.005,dropped:false)
        counts.attempt(at:1.0) // static IDR
        counts.callback(after:0.003,dropped:false)
        let next = counts.sample()
        precondition(next.capture.peakMS == 250 && next.capture.atLeast50 == 1 && next.capture.atLeast250 == 1)
        precondition(next.replacedVT == 0 && next.replacedOther == 1 && next.newestMS == 31)
        precondition(next.encode.peakMS == 593 && next.encode.atLeast50 == 2 && next.encode.atLeast250 == 2)
        precondition(next.callbacks == 2 && next.cadenceSeconds == 0.03125 && abs(next.callbackSeconds-0.008) < 1e-8)
    }

    static func testCadence() {
        var clock = DeskCadence()
        let tick = DeskCadence.tick
        precondition(clock.wait(at:0) == 0)
        clock.submitted(at:0)
        precondition(abs(clock.wait(at:tick/2) - tick/2) < 1e-8)
        // Simulate 1 ms late dispatch on each tick. There must be no drift.
        for i in 1...600 {
            let due = Double(i)*tick
            precondition(clock.wait(at:due-0.003) > 0.0029)
            precondition(clock.wait(at:due+0.001) == 0)
            clock.submitted(at:due+0.001)
        }
        let delayed = 601*tick + 0.012
        clock.submitted(at:delayed)
        precondition(clock.wait(at:delayed) >= tick-0.00301)
        precondition(clock.wait(at:100) == 0)
        clock.submitted(at:100)
        precondition(abs(clock.wait(at:100) - tick) < 1e-8)
        print("PASS   120 Hz deadlines, bounded late recovery and idle reset")
        var relay = DeskCadence(lightweight:true)
        precondition(clock.keyInterval == 1200 && relay.keyInterval == 7200)
        relay.submitted(at:0)
        precondition(relay.rate == 120 && abs(relay.wait(at:0)-tick) < 1e-8)
        precondition(DeskCadence(hz:144).rate == 120 && DeskCadence(hz:0).rate == 120)
        precondition(DeskCadence(lightweight:true,hz:90).rate == 90)
        let start = relay.encoderPTS(previous:0,elapsed:101,now:1,relay:true)
        precondition(start == 90_000)
        let resumed = relay.encoderPTS(previous:start,elapsed:0.73,now:1.73,relay:true)
        precondition(resumed == start+1500)
        precondition(relay.encoderPTS(previous:resumed,elapsed:tick,now:1.73+tick,relay:true) == resumed+750)
        precondition(relay.encoderPTS(previous:start,elapsed:0,now:1,relay:true) == start+1)
        var slow = DeskCadence(hz:30)
        precondition(slow.encoderPTS(previous:start,elapsed:1,now:2,relay:true) == start+3000)
        precondition(clock.encoderPTS(previous:start,elapsed:1,now:2,relay:false) == start+90_000)
        print("PASS   Relay VT timestamps bound idle credit, preserve cadence and keep LAN wall time")
        precondition(DeskCapture.dimensions(3024,1964,viewport:(2880,1800,144)) == (2772,1800))
        precondition(DeskCapture.dimensions(3024,1964,viewport:(1800,2880,144)) == (1800,1170))
        precondition(DeskCapture.dimensions(3024,1964,viewport:(2769,1800,120)) == (2768,1798))
        precondition(DeskCapture.dimensions(800,600,viewport:(2880,1800,144)) == (800,600))
        precondition(DeskCapture.dimensions(3025,1965) == (3024,1964))
        precondition(DeskCapture.dimensions(3840,2160,viewport:(2560,1440,120)) == (2560,1440))
        print("PASS   native pixels, viewport fit, portrait, no upscaling, even 4:2:0 sizes")
    }

    // Feed a paced producer independently of VT. Waiting on every callback
    // before submitting the next image would conceal backpressure.
    static func testRealtime(_ width: Int,_ height: Int, shortWriterTail: Bool = false) throws {
        let queue = DispatchQueue(label:"dev.leo.touchlab.realtime",qos:.userInitiated)
        let pictures = (0..<8).map { picture(width,height,$0) }
        let counts = CaptureCounts()
        var times = [Double](), keys = [Int]()
        let enc = try queue.sync {
            // Alternate a temporary refusal and an available writer. No
            // screen access, network traffic, or forced result timing.
            var busy = true
            let limit: DeskH264.Limit? = shortWriterTail ? { (0,8_000_000,true) } : nil
            let lookahead: ((Int) -> Int?)? = shortWriterTail ? { _ in
                defer { busy.toggle() }
                return busy ? nil : 8_000_000
            } : nil
            return try DeskH264(width:width,height:height,bitrate:8_000_000,queue:queue,lightweight:true,
                         hz:144,initialFast:shortWriterTail,limit:limit,lookahead:lookahead,handoff:limit,
                         counts:counts,onFrame:{ data,key,w,h in
                precondition(w == width && h == height && data.count <= 2_097_152)
                if key { keys.append(data.count) }
                times.append(ProcessInfo.processInfo.systemUptime)
            },onError:{ fatalError($0) })
        }
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0..<240 {
            let delay = start + Double(i)/120 - ProcessInfo.processInfo.systemUptime
            if delay > 0 { Thread.sleep(forTimeInterval:delay) }
            queue.sync { enc.submit(pictures[i % pictures.count]) }
        }
        Thread.sleep(forTimeInterval:0.15)
        let count = queue.sync { times.count }
        Thread.sleep(forTimeInterval:0.15)
        queue.sync {
            enc.stop()
            let stats = counts.sample()
            precondition(count == times.count && count > 1 && !keys.isEmpty)
            precondition(stats.images == 240 && stats.attempts == count+stats.dropped)
            if shortWriterTail {
                precondition(stats.depth <= 2 &&
                             stats.lookaheadRetries <= stats.lookaheadMisses*DeskEncodeQueue.recheckDelays.count)
                precondition(stats.lookaheadRecovered <= min(stats.parallel,stats.lookaheadRetries))
                print("Synthetic writer refusal / timer checks / admissions",
                      stats.lookaheadMisses,stats.lookaheadRetries,stats.lookaheadRecovered)
            }
            let fps = Double(count-1)/(times.last! - times.first!)
            print("\(width)×\(height) 120 Hz synthetic input · \(enc.bitrate) bps · \(count)/240 frames · \(String(format:"%.2f",fps)) fps · VT peak \(stats.peakMS) ms · VT drops \(stats.dropped) · IDR bytes \(keys)")
        }
    }

    static func testPredictionClock() {
        var clock = DeskCadence(lightweight:true,hz:120)
        var pts: Int64 = 90_000
        func step(_ dt: Double, fast: Bool = true) -> Int64 {
            let before = pts
            pts = clock.encoderPTS(previous:pts,elapsed:dt,now:2,relay:true,fastPrediction:fast)
            return pts-before
        }
        let tick = DeskCadence.tick
        precondition(step(tick) == 750 && step(0.044) == 844)
        precondition(step(tick) == 832 && step(0.2) == 1500)
        precondition(step(tick) == 750 && step(2*tick,fast:false) == 1500)
        precondition(step(2*tick) == 1500 && step(tick) == 1406)
        let ticks = (0..<240).map { step($0%2 == 0 ? tick : 2*tick) }
        precondition(ticks.allSatisfy { (750...1500).contains($0) })
        // Half a tick per rounding step with a 7/8 weight can accumulate
        // to exactly four ticks (44.4 microseconds) in steady state.
        precondition(abs(ticks.suffix(120).reduce(0,+)-120*1125) <= 120*4)
        precondition(clock.encoderPTS(previous:pts,elapsed:tick,now:7,relay:false,fastPrediction:true) == 630_000)
        precondition(step(tick) == 750)
        print("PASS   Fast prediction clock bounds jitter and resets on key, idle or route change")
    }

    static func main() throws {
        testTwoFrameOrder()
        testTailRechecks()
        testCaptureCounts()
        testPredictionClock()
        if CommandLine.arguments.dropFirst().elementsEqual(["--capture-stats"]) { return }
        if CommandLine.arguments.dropFirst().elementsEqual(["--lookahead"]) {
            try testRealtime(2772,1800,shortWriterTail:true)
            return
        }
        testKeyBudget()
        testCadence()
        precondition(DeskCapture.dimensions(3024,1964) == (3024,1964))
        precondition(DeskCapture.dimensions(2560,1440) == (2560,1440))
        precondition(DeskCapture.dimensions(1440,2560) == (1440,2560))
        precondition(DeskCapture.dimensions(5120,4096) == (4096,3276))
        precondition(DeskCapture.dimensions(1280,800) == (1280,800))
        let args = CommandLine.arguments
        let udp = args.count == 2 && args[1] == "--udp"
        let light = udp || (args.count == 3 && args[1] == "--sample-light")
        precondition(args.count == 1 || light || args.count == 3 && args[1] == "--sample")
        let initial = udp ? 32_000_000 : (light ? 650_000 : 4_000_000)
        let reduced = udp ? 8_000_000 : (light ? 400_000 : 2_000_000)
        let pad = DeskCapture.dimensions(3024,1964,viewport:(2880,1800,144))
        if udp {
            try testRelayKeys(pad.0,pad.1)
            try testRealtime(pad.0,pad.1)
            try testPausedRelay(pad.0,pad.1)
        }
        for (w,h) in (udp ? [pad] : (light ? [(960,624)] : [(1920,1246),(1920,1080)])) {
            let queue = DispatchQueue(label:"dev.leo.touchlab.synthetic")
            let sink = Sink()
            var checks = 0, holds = 0, target = initial
            let enc = try queue.sync {
                try DeskH264(width:w,height:h,bitrate:target,queue:queue,lightweight:light,initialFast:udp,limit:{
                    checks += 1
                    let fast = udp && target == initial
                    if holds > 0 { holds -= 1; return (0.025,target,fast) }
                    return (0,target,fast)
                },
                    onFrame:{ data,key,x,y in
                        precondition(x == w && y == h)
                        sink.receive(data,key)
                    },onError:{ fatalError($0) })
            }
            let a = picture(w,h,0), b = picture(w,h,1)
            // No callbacks can drain while the burst is being submitted on
            // this queue. Only the first and the newest picture may survive.
            queue.sync {
                enc.submit(a)
                for _ in 0..<50 { enc.submit(a) }
                enc.submit(b)
            }
            sink.wait()
            sink.wait()
            precondition(queue.sync { sink.frames.count == 2 && sink.keyframes == 1 })
            for i in 2..<32 {
                let frame = picture(w,h,i)
                let before = queue.sync { () -> Int in
                    let count = checks
                    if i == 2 {
                        target = reduced
                        holds = 2
                        for _ in 0..<50 { enc.submit(a) }
                        precondition(checks == count+1 && enc.bitrate == initial)
                    } else if i == 3 { target = initial }
                    enc.submit(frame)
                    return count
                }
                // No further input: one timer must recheck, then submit only
                // the latest position after two deferrals without a restart.
                sink.wait()
                queue.sync {
                    // The relay path can recheck after a cadence wait or a
                    // hardware rate-control drop. Require both deferrals,
                    // exactly one resulting picture and the requested rate.
                    let minimum = i == 2 ? 3 : 1
                    precondition(light ? checks-before >= minimum : checks-before == minimum)
                    precondition(enc.bitrate == target && sink.frames.count == i+1)
                }
                Thread.sleep(forTimeInterval:DeskCadence.tick)
            }
            // No new surface after a receiver signals loss. A fresh IDR must
            // still arrive, even for a second request inside the throttle.
            let before = queue.sync { sink.keyframes }
            if h == 1246 && args.count == 1 {
                // Advancing wall time used to force an expensive IDR even
                // when just one small patch changed after a pause.
                Thread.sleep(forTimeInterval:1.05)
                queue.sync { enc.submit(a) }
                sink.wait()
                precondition(queue.sync { sink.keyframes == before })
                print("PASS   a one-second idle interval does not force an IDR")
            }
            let pictures = queue.sync { sink.frames.count }
            queue.sync { enc.requestKeyframe() }
            sink.wait()
            queue.sync { for _ in 0..<50 { enc.requestKeyframe() } }
            sink.wait()
            let stoppedAt = queue.sync { () -> Int in
                holds = 1
                enc.submit(a)
                precondition(holds == 0)
                enc.stop()
                enc.requestKeyframe()
                enc.submit(a)
                return checks
            }
            precondition(sink.signal.wait(timeout:.now()+0.15) == .timedOut)
            precondition(queue.sync { checks == stoppedAt })
            precondition(sink.keyframes == before+2 && sink.frames.count == pictures+2)
            print("\(w)×\(h) hardware AVC · \(sink.frames.count) frames · \(sink.keyframes) IDR · backpressure, \(initial)→\(reduced)→\(initial) bps, static refresh and stop OK")
            if args.count == 3 && (light || h == 1246) {
                // An access unit delimiter preserves the individual callback
                // boundaries in the file. VideoLoop removes it on replay.
                let sample = sink.frames.reduce(into:Data()) {
                    $0.append(contentsOf:[0,0,0,1,9,0xf0])
                    $0.append($1)
                }
                try sample.write(to:URL(fileURLWithPath:args[2]),options:.withoutOverwriting)
            }
        }
    }
}
