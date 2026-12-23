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
                try DeskH264(width:w,height:h,bitrate:rate,queue:queue,lightweight:true,limit:limit,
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

    static func testCadence() {
        let counts = CaptureCounts()
        counts.image()
        counts.attempt()
        counts.callback(after:0.0127,dropped:true)
        counts.callback(after:0.003,dropped:false)
        precondition(counts.sample() == (1,1,1,12))
        precondition(counts.sample() == (0,0,0,0))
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
    static func testRealtime(_ width: Int,_ height: Int) throws {
        let queue = DispatchQueue(label:"dev.leo.touchlab.realtime",qos:.userInitiated)
        let pictures = (0..<8).map { picture(width,height,$0) }
        let counts = CaptureCounts()
        var times = [Double](), keys = [Int]()
        let enc = try queue.sync {
            try DeskH264(width:width,height:height,bitrate:8_000_000,queue:queue,lightweight:true,
                         hz:144,counts:counts,onFrame:{ data,key,w,h in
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
            let fps = Double(count-1)/(times.last! - times.first!)
            print("\(width)×\(height) 120 Hz synthetic input · \(enc.bitrate) bps · \(count)/240 frames · \(String(format:"%.2f",fps)) fps · VT peak \(stats.peakMS) ms · VT drops \(stats.dropped) · IDR bytes \(keys)")
        }
    }

    static func main() throws {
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
        }
        for (w,h) in (udp ? [pad] : (light ? [(960,624)] : [(1920,1246),(1920,1080)])) {
            let queue = DispatchQueue(label:"dev.leo.touchlab.synthetic")
            let sink = Sink()
            var checks = 0, holds = 0, target = initial
            let enc = try queue.sync {
                try DeskH264(width:w,height:h,bitrate:target,queue:queue,lightweight:light,limit:{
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
