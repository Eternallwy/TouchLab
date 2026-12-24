import CryptoKit
import VideoToolbox
import Foundation

// Exercise the real encoder, admission controller and UDP writer with synthetic
// scrolling glyphs. ACKs are simulated 45 ms after local sends. No desktop,
// tablet, remote peer or screen permission is used. Counts are not Pad FPS.
@main
struct SwipeVideoTest {
    static func page(_ width: Int, _ height: Int, _ offset: Int) -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let props = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        precondition(CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         props,&pixel) == noErr)
        let b = pixel!
        precondition(CVPixelBufferLockBaseAddress(b,[]) == noErr)
        defer { CVPixelBufferUnlockBaseAddress(b,[]) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b,0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(b,0)!.assumingMemoryBound(to:UInt8.self)
        memset(luma,40,stride*height)
        memset(CVPixelBufferGetBaseAddressOfPlane(b,1)!,128,CVPixelBufferGetBytesPerRowOfPlane(b,1)*height/2)
        for y in 0..<height where y%27 > 4 && y%27 < 22 {
            for x in 0..<width {
                let u = x + offset
                let col = u/16, row = y/27
                if u%16 < 3 || u%16 > 13 || col%57 >= 41 || row%13 > 8 { continue }
                let bits = (col*23_413_459 + row*92_737) ^ (col*row)
                let bit = ((y%27)/3*6 + (u%16)/2)%26
                if (bits>>bit)&1 != 0 { luma[y*stride+x] = 202 }
            }
        }
        return b
    }

    @MainActor static func main() async throws {
        let w = 2772, h = 1800
        let pictures = (0...32).map { page(w,h,$0*28) }
        let profiled = ProcessInfo.processInfo.environment["TOUCHLAB_TEST_RELAY_SWEEP"] == "1"
        for cuts in (profiled ? [0] : [3,1,0]) {
            var receiver: LiveSocket?
            receiver = try LiveSocket(LiveEndpoint(host:inet_addr("127.0.0.1"))) { receiver?.read { _,_ in } }
            let socket = receiver!
            defer { socket.stop(); receiver = nil }
            let wire = VideoWire(key:SymmetricKey(size:.bits128),client:8,epoch:1,display:0,count:1)
            let queue = DispatchQueue(label:"dev.leo.touchlab.swipetest",qos:.userInitiated)
            let counts = CaptureCounts()
            let sender = VideoSender(fd:try socket.videoDescriptor(),target:socket.local,wire:wire,lightweight:true) {
                fatalError("unexpected reference loss")
            }
            defer { sender.stop() }
            func now() -> Double { ProcessInfo.processInfo.systemUptime }
            let loss = UInt32(cuts*4)
            sender.setFast(true,relayCeiling:profiled ? 7_600_000 : nil)
            _ = sender.encodingLimit()
            // Seed the controller via its ordinary cooldown and loss rules.
            // The optional profiled run simulates low queueing during motion.
            for step in 0...cuts {
                sender.renew(now()-0.55*Double(cuts-step),received:0,lost:UInt32(4*step))
            }
            let target = sender.encodingLimit().bitrate
            let enc = try queue.sync {
                try DeskH264(width:w,height:h,bitrate:target,queue:queue,lightweight:true,
                    hz:120,initialFast:true,limit:sender.encodingLimit,lookahead:sender.lookaheadRate,
                    handoff:sender.handoffLimit,counts:counts,onFrame:sender.submit,
                    onError:{ fatalError($0) })
            }
            let start = now()
            var sent = 0, bytes = 0, skipped = 0
            var acks = [(Double, UInt32)](), ack = UInt32(0)
            var buckets = [Int](repeating:0,count:6)
            for i in 0..<750 {
                let delay = start+Double(i)/120-now()
                if delay > 0 { try await Task.sleep(nanoseconds:UInt64(delay*1e9)) }
                let t = now()
                let sample = sender.sample()
                sent += sample.0
                bytes += sample.1
                skipped += sample.2
                if i < 720 { buckets[i/120] += sample.0 }
                if sample.0 > 0 { acks.append((t+0.045,UInt32(sent))) }
                let previous = ack
                while let first = acks.first, first.0 <= t { ack = acks.removeFirst().1 }
                sender.control(t,recovering:false)
                if previous != ack || i%14 == 0 { sender.renew(t,received:ack,lost:loss) }
                if profiled && i%15 == 0 && ack > 0 {
                    sender.delivery(VideoDelivery(sequence:UInt64(i),frame:ack,delayMS:8,
                                                  bytes:90_000,intervalMS:125),at:t)
                }
                if i < 720 {
                    let step = profiled && i%120 >= 60 ? 4 : 1
                    let image = pictures[abs((i*step)%64-32)]
                    queue.sync { enc.submit(image) }
                }
            }
            queue.sync { enc.stop() }
            let stats = counts.sample()
            if profiled {
                let report = sender.predictionSample()
                let (total,large,slow,peak,bytes,wide) = report.train
                let (count,elapsed,over64,boosted,saved,rescued) = report.burst
                let (split,advance,splitUS,wireBytes,largeBytes,predictionBytes) = report.split
                precondition(split <= large && splitUS <= elapsed && wireBytes <= split*bytes)
                precondition(largeBytes > 0 && largeBytes <= predictionBytes && largeBytes < large*bytes)
                print("Split \(split), estimated advance \(advance) us, large P payload \(largeBytes) / \(predictionBytes) bytes")
                precondition(large == count && count > 0)
                print("Mean large P data \(elapsed/count) us, over 64 parts \(over64), idle boosts \(boosted), estimated savings \(saved) us, deadline boosts \(rescued)")
                print("Fast P frames \(total), large \(large), data ≥33ms \(slow), peak \(peak)ms, largest wire bytes \(bytes), wide \(wide)")
                precondition(total > 0 && large > 0 && wide == large && slow <= large)
            }
            print("Concurrent submissions \(stats.parallel), depth \(stats.depth), held \(stats.held), peak handoff \(stats.outputMS) ms")
            precondition(stats.depth == 2 && stats.parallel > 0)
            precondition(stats.attempts == stats.outputs+stats.dropped && stats.outputs == sent)
            print("Synthetic sweep \(w)×\(h), rate \(target)→\(sender.encodingLimit().bitrate), sent per second \(buckets), bytes \(bytes), attempts \(stats.attempts), VT peak \(stats.peakMS) ms, VT drops \(stats.dropped), skipped \(skipped), sent \(sent)")
            precondition(stats.images == 720 && sent > 0 && skipped == 0 && ack == sent)
        }
    }
}
