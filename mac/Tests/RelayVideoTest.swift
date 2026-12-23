import CryptoKit
import Darwin
import Foundation

// Pure receipt-window checks plus a loopback-only path through the real writer.
// No screen, production credentials or gesture injection are used.
@main
struct RelayVideoTest {
    static func windowTest() {
        var window = RelayWindow()
        precondition(window.requiresKey && !window.blocked)
        window.sent(1,bytes:39_000,key:true,at:1)
        for i in 1...10 {
            precondition(!window.feedback(0,wantsKey:true,active:false,at:1+Double(i)/10))
            precondition(window.blocked)
        }
        precondition(!window.feedback(99,wantsKey:true,active:false,at:2.15))
        precondition(window.feedback(0,wantsKey:true,active:false,at:2.21))
        precondition(window.requiresKey && !window.blocked)
        window.sent(2,bytes:12_000,key:true,at:2.4)
        precondition(!window.feedback(1,wantsKey:true,active:false,at:3.7))
        precondition(window.blocked && window.acknowledged == 0)
        precondition(!window.feedback(2,wantsKey:false,active:false,at:3.8))
        precondition(!window.blocked && window.acknowledged == 2)
        for i in 3...14 {
            precondition(!window.blocked)
            window.sent(UInt32(i),bytes:800,key:false,at:4)
        }
        precondition(window.blocked)
        precondition(!window.feedback(3,wantsKey:false,active:false,at:4.3))
        precondition(!window.blocked)
        window.sent(15,bytes:900,key:false,at:4.32)
        precondition(window.blocked)
        precondition(!window.feedback(15,wantsKey:false,active:false,at:4.5))
        window.sent(16,bytes:20_000,key:false,at:4.6)
        window.sent(17,bytes:12_000,key:false,at:4.7)
        precondition(window.blocked)
        precondition(!window.feedback(5,wantsKey:false,active:false,at:4.8))
        precondition(window.blocked)
        precondition(!window.feedback(16,wantsKey:false,active:false,at:4.9))
        precondition(!window.blocked)
        precondition(window.feedback(16,wantsKey:false,active:false,at:6.2))
        window.failed(at:6.3)
        precondition(window.blocked && !window.feedback(17,wantsKey:true,active:false,at:6.8))
        precondition(window.feedback(17,wantsKey:true,active:false,at:7.6))
        print("PASS   TL4 首帧确认、超时退避、旧反馈隔离、初始 12 帧及 32 KB 阈值、发送失败退避")
    }

    static func adaptiveWindowTest() {
        var w = RelayWindow()
        w.sent(1,bytes:8200,key:true,at:0)
        precondition(w.rejectsEncoded(admittedLimit:16))
        precondition(!w.feedback(1,wantsKey:false,active:false,at:0.41))
        for n in UInt32(2)...13 {
            w.sent(n,bytes:650,key:false,at:1+Double(n-2)/30)
        }
        precondition(w.blocked && w.rejectsEncoded(admittedLimit:0))
        for i in 0..<10 {
            precondition(!w.feedback(1,wantsKey:false,active:false,at:1.37+Double(i)*0.005))
        }
        precondition(w.frameLimit == 12 && w.blocked)
        let first = w.windowSample(at:1.42)
        precondition(first.limit == 12 && first.acks == 1 && first.byteMS == 0 && first.frameMS > 50)
        // Four real advances, then ramp by at most one frame per report.
        // Each sample has 470 ms of elapsed time, with very small pictures.
        for i in 0..<7 {
            let t = 1.47 + Double(i)/30
            precondition(!w.feedback(UInt32(2+i),wantsKey:false,active:false,at:t))
            precondition(w.frameLimit == 12+max(0,i-2))
            w.sent(UInt32(14+i),bytes:650,key:false,at:t)
        }
        for id in UInt32(21)...23 { w.sent(id,bytes:650,key:false,at:1.7+Double(id-21)/30) }
        precondition(w.frameLimit == 16 && !w.blocked)
        var loss = w
        precondition(!loss.feedback(8,wantsKey:false,active:false,at:1.78,lost:1))
        precondition(loss.blocked && loss.frameLimit == 12 && loss.rejectsEncoded(admittedLimit:0))
        precondition(!loss.rejectsEncoded(admittedLimit:16))
        loss.sent(24,bytes:650,key:false,at:1.79)
        precondition(loss.rejectsEncoded(admittedLimit:16))
        var gap = w
        precondition(!gap.feedback(8,wantsKey:false,active:false,at:2.1))
        precondition(gap.frameLimit == 12 && gap.blocked)
        w.sent(24,bytes:650,key:false,at:1.8)
        precondition(w.blocked && w.rejectsEncoded(admittedLimit:17))
        let peak = w.windowSample(at:1.85)
        precondition(peak.peak == 16 && peak.extra == 4 && peak.acks == 7 && peak.frameMS >= 49)
        let next = w.windowSample(at:1.85)
        precondition(next.frameMS == 0 && next.extra == 0 && next.acks == 0)
        precondition(!w.feedback(24,wantsKey:false,active:false,at:2))
        w.sent(25,bytes:32_000,key:false,at:2.0)
        precondition(w.frameLimit == 12 && w.rejectsEncoded(admittedLimit:16))
        let heavy = w.windowSample(at:2.125)
        precondition(heavy.byteMS == 125 && heavy.frameMS >= 149)
        w.failed(at:2.125)
        precondition(w.blocked && w.frameLimit == 12 && w.rejectsEncoded(admittedLimit:16))
        print("PASS   TL4 小帧从 12 渐增至 16，旧回执不扩窗、切换时保留已编码帧、停滞和丢失收窗、字节保护与分段计时")
    }

    static func budgetTest() {
        var budget = VideoBudget(lightweight:true)
        precondition(budget.bitrate == 650_000)
        budget.control(1,recovering:true)
        budget.feedback(1.1,sent:0,received:0,lost:0)
        precondition(budget.wait(at:1.2,queued:false,sendingUntil:0) == 0)
        precondition(budget.permitsRepair(at:1.2))
        precondition(!budget.permitsRepair(at:1.47) && budget.wait(at:1.47,queued:false,sendingUntil:0) > 0)
        budget.control(1.2,recovering:false)
        precondition(budget.wait(at:1.21,queued:false,sendingUntil:0) == 0)
        budget.feedback(2,sent:12,received:2,lost:0)
        precondition(budget.bitrate == 400_000)
        for i in 1...320 {
            let t = 2+Double(i)/10
            budget.feedback(t,sent:UInt32(i+16),received:UInt32(i+14),lost:0)
        }
        precondition(budget.bitrate > 750_000 && budget.bitrate <= 8_000_000)
        let rate = VideoPacer.rate(size:25_000,idr:true,bitrate:650_000,lightweight:true)
        var pacer = VideoPacer()
        precondition(pacer.delay(at:0,bytes:1188,rate:rate,lightweight:true)==0)
        precondition(pacer.delay(at:0,bytes:1188,rate:rate,lightweight:true)>0)
        print("PASS   TL4 握手优先、逐包限速、积压降速、稳定恢复及轻量码率上限")
    }

    static func recoveryTest() {
        var w = RelayWindow()
        w.sent(1,bytes:18_000,key:true,at:1)
        precondition(!w.feedback(1,wantsKey:false,active:false,at:1.25))
        w.sent(2,bytes:1_500,key:false,at:1.55)
        precondition(!w.feedback(1,wantsKey:true,active:false,at:1.81))
        precondition(!w.feedback(2,wantsKey:false,active:false,at:1.92))
        // A delayed duplicate referring to an older decode frontier is inert.
        precondition(!w.feedback(1,wantsKey:true,active:false,at:2))
        precondition(!w.requiresKey && !w.blocked)
        w.sent(3,bytes:2_000,key:false,at:2.01)
        precondition(!w.feedback(2,wantsKey:true,active:true,at:2.3,lost:1))
        precondition(w.feedback(2,wantsKey:false,active:false,at:2.4,lost:1))
        precondition(w.requiresKey && w.bytes == 0)
        precondition(!w.feedback(2,wantsKey:true,active:false,at:2.45,lost:2))
        w.sent(4,bytes:12_000,key:true,at:2.5)
        precondition(!w.feedback(2,wantsKey:true,active:false,at:2.9,lost:2))
        precondition(!w.feedback(4,wantsKey:false,active:false,at:3,lost:3))
        // A decoder reset without packet loss also needs an eventual repair.
        precondition(!w.feedback(4,wantsKey:true,active:false,at:3.1,lost:3))
        precondition(w.feedback(4,wantsKey:true,active:false,at:3.22,lost:3))
        w.sent(5,bytes:10_000,key:true,at:3.3)
        precondition(!w.feedback(5,wantsKey:false,active:false,at:3.55,lost:3))
        w.sent(6,bytes:1_300,key:false,at:3.6)
        precondition(w.feedback(5,wantsKey:true,active:false,at:3.9,lost:4))
        let sample = w.recovery(at:4)
        precondition(sample.keys == 3 && sample.refreshes == 3 && sample.requests == 8 &&
                     sample.keyMS == 1000 && sample.failures == 0)
        let empty = w.recovery(at:5)
        precondition(empty.keyMS == 0 && empty.requests == 0 && empty.refreshes == 0)
        print("PASS   TL4 软请求随进度撤销，真丢帧、发送中丢帧、解码重置分别仅触发一次恢复")
    }

    static func pacingTest() {
        let r = VideoPacer.rate(size:22_000,idr:true,bitrate:400_000,lightweight:true)
        precondition(r < 1_000_000 && r >= 540_000)
        precondition(VideoPacer.wireBytes(1121,includeParity:false) == 1257)
        precondition(VideoPacer.wireBytes(1121) == 2445)
        var w = RelayWindow()
        w.sent(1,bytes:10_000,key:true,at:1)
        precondition(!w.feedback(1,wantsKey:false,active:false,at:1.25))
        w.sent(2,bytes:400,key:false,at:1.3)
        w.pace(start:1.3,end:1.3,amount:400,bitrate:400_000)
        precondition(w.pacingDelay(at:1.3) == 0)
        w.sent(3,bytes:18_000,key:false,at:2.09)
        w.pace(start:2,end:2.09,amount:18_000,bitrate:400_000)
        precondition(abs(w.pacingDelay(at:2.09)-0.06)<0.001 && w.pacingDelay(at:2.15) == 0)
        let paced = w.recovery(at:2.12).paceMS + w.recovery(at:2.2).paceMS
        precondition((58...60).contains(paced) && w.recovery(at:3).paceMS == 0)
        var b = VideoBudget(lightweight:true)
        b.feedback(1,sent:4,received:2,lost:0,relayBytes:26_000,ackDelay:0.5)
        precondition(b.bitrate < 650_000)
        print("PASS   TL4 预测帧实际字节计量、大帧平滑、分段统计与低帧数高字节拥塞降速")
    }

    static func highLatencyTest() {
        var budget = VideoBudget(lightweight:true)
        var window = RelayWindow()
        window.sent(1,bytes:11000,key:true,at:1)
        let first = window.sample(at:1.125)
        precondition(first.count == 1 && first.bytes == 11000 && first.blockedMS == 125)
        precondition(!window.feedback(1,wantsKey:false,active:false,at:1.3125))
        let second = window.sample(at:1.5)
        precondition(second.blockedMS == 187 && second.ackMS == 312)
        let clean = window.sample(at:1.6)
        precondition(clean.count == 0 && clean.bytes == 0 && clean.blockedMS == 0 && clean.ackMS == 0)
        // 10 frames in flight are normal at 30 Hz with ~333 ms RTT.
        // A steady flow must avoid repeatedly forcing the encoder down to
        // its minimum bitrate. Do not raise bitrate near the window cap.
        for n in UInt32(2)...310 {
            let t = 2 + Double(n)/30
            window.sent(n,bytes:800,key:false,at:t)
            if n < 12 { continue }
            precondition(!window.feedback(n-10,wantsKey:false,active:false,at:t))
            budget.feedback(t,sent:n,received:window.acknowledged,lost:0,
                            relayBytes:window.bytes,ackDelay:window.ackDelay)
            precondition(budget.bitrate == 650_000 && !window.blocked)
        }
        let steady = window.sample(at:12.35)
        precondition(steady.count == 11 && steady.bytes == 8800 && steady.ackMS == 333)
        for (bytes,delay,lost) in [(16_000,0.32,0),(8_000,0.40,0),(8_000,0.32,1)] {
            var slow = budget
            slow.feedback(12.4,sent:311,received:301,lost:UInt32(lost),relayBytes:bytes,ackDelay:delay)
            precondition(slow.bitrate < 650_000)
        }
        // Old ACKs cannot be used to claim progress or a short RTT.
        precondition(!window.feedback(300,wantsKey:false,active:false,at:12.4))
        precondition(window.ackDelay == nil)
        budget.feedback(12.4,sent:310,received:window.acknowledged,lost:0,
                        relayBytes:window.bytes,ackDelay:window.ackDelay)
        precondition(budget.bitrate < 650_000)
        print("PASS   TL4 高往返轻载保速，积压、回执停滞和丢帧降速，分段统计不重复")
    }

    // A relay with 1 Mbps of egress, a 150 ms base RTT and feedback every
    // 120 ms. Offer more than twice its capacity for 25 seconds. Verify that
    // queueing remains bounded without relaxing any control deadline.
    static func bottleneck() {
        var window = RelayWindow()
        var packets = [(UInt32,Double)]()
        var available = 0.0, worst = 0.0, feedback = 0.0
        var sent: UInt32 = 0, ack: UInt32 = 0
        for tick in 0..<750 {
            let now = Double(tick)/30
            if now >= feedback {
                feedback += 0.12
                while let item = packets.first, item.1 <= now {
                    ack = item.0
                    packets.removeFirst()
                }
                precondition(!window.feedback(ack,wantsKey:ack==0,active:false,at:now))
            }
            if window.blocked { continue }
            let size = VideoPacer.wireBytes(sent==0 ? 15_000 : 9_000)
            sent += 1
            available = max(now,available) + Double(size)*8*1.12/1_000_000
            packets.append((sent,available+0.15))
            window.sent(sent,bytes:size,key:sent==1,at:now)
            worst = max(worst,available-now)
        }
        precondition(worst < 0.40 && sent < 350 && ack > 120)
        print("PASS   1 Mbps 队列模拟，累计确认 \(ack) 帧，最大排队 \(Int(worst*1000)) 毫秒")
    }

    // Run a 30 Hz source through an ordered 1 Mbps bottleneck. Include
    // application bytes, tail parity, explicit pacing, bursty predictions,
    // control traffic, 270 ms of RTT and a 180 ms delivery pause every 4 s.
    // The receiver has no hard loss. Speculative feedback must not cause
    // a stream of replacement keyframes when delayed ACKs catch up.
    static func relayJitter() {
        var w = RelayWindow()
        var b = VideoBudget(lightweight:true)
        var inFlight = [(number:UInt32, arrival:Double)]()
        var sent: UInt32 = 0, received: UInt32 = 0
        var linkFree = 0.0, activeUntil = 0.0, lastArrival = 0.0
        var nextFrame = 0.0, nextReport = 0.0, worst = 0.0
        var encoding: (start:Double, bytes:Int, rate:Int, idr:Bool)?
        var bursts = 0, soft = 0
        for tick in 0..<30_000 {
            let t = Double(tick)/1000
            if let f = encoding, t >= activeUntil {
                w.sent(sent,bytes:f.bytes,key:f.idr,at:activeUntil)
                if !f.idr { w.pace(start:f.start,end:activeUntil,amount:f.bytes,bitrate:f.rate) }
                encoding = nil
            }
            if tick % 50 == 0 { b.control(t,recovering:false) }
            while let item = inFlight.first, item.arrival <= t {
                received = item.number
                inFlight.removeFirst()
            }
            if t >= nextReport {
                let ask = tick % 4000 >= 3300 && soft < tick/4000 + 1
                if ask { soft += 1 }
                precondition(!w.feedback(received,wantsKey:ask,active:activeUntil>t,at:t))
                b.feedback(t,sent:encoding == nil ? sent : sent-1,received:w.acknowledged,lost:0,
                           relayBytes:w.bytes,ackDelay:w.ackDelay)
                nextReport = t + 0.060
            }
            if t < nextFrame || activeUntil>t || w.blocked || w.pacingDelay(at:t)>0 { continue }
            if b.wait(at:t,queued:false,sendingUntil:activeUntil)>0 { continue }
            nextFrame = t + 1.0/30
            let idr = sent == 0
            let size = idr ? 19_000 : (sent % 46 == 0 ? 17_000 : sent % 4 == 0 ? 1200 : 610)
            if size==17_000 { bursts += 1 }
            let bytes = VideoPacer.wireBytes(size,includeParity:idr)
            let rate = VideoPacer.rate(size:size,idr:idr,bitrate:b.bitrate,lightweight:true)
            let duration = Double(bytes)*8/rate
            activeUntil = t+duration
            linkFree = max(activeUntil,max(t,linkFree)+Double(bytes)*8*1.12/1_000_000)
            worst = max(worst,linkFree-t)
            let hold = tick%4000 >= 3000 && tick%4000 <= 3180 ? 0.180 : 0.0
            lastArrival = max(lastArrival,linkFree+0.270+hold)
            sent+=1
            inFlight.append((sent,lastArrival))
            encoding = (t,bytes,b.bitrate,idr)
        }
        let stats=w.recovery(at:30)
        precondition(soft==7 && bursts>10 && stats.refreshes==0 && stats.keys==1)
        precondition(worst<0.35 && received>600 && sent-received<=12)
        print("PASS   270 ms 往返与周期抖动模拟，确认 \(received) 帧，\(soft) 次暂时缺帧未触发额外关键帧")
    }

    static func udpIdrTest() {
        var w = RelayWindow()
        w.setFast(true,at:0)
        // A display switch does not reset the tablet's cumulative losses.
        precondition(!w.feedback(0,wantsKey:false,active:false,at:0,lost:17))
        w.sent(1,bytes:12_000,key:true,at:0.01)
        precondition(!w.feedback(0,wantsKey:true,active:false,at:0.17,lost:18,allowFastRepair:true))
        precondition(!w.feedback(0,wantsKey:true,active:false,at:0.23,lost:18,allowFastRepair:true))
        precondition(w.blocked && w.acknowledged == 0)
        var tcp = w
        tcp.setFast(false,at:0.24)
        precondition(!tcp.feedback(0,wantsKey:true,active:false,at:0.29,lost:18,allowFastRepair:true))
        tcp.setFast(true,at:0.30)
        precondition(!tcp.feedback(0,wantsKey:true,active:false,at:0.34,lost:18,allowFastRepair:true))
        precondition(!w.feedback(0,wantsKey:true,active:false,at:0.26,lost:18)) // control paused
        precondition(!w.feedback(0,wantsKey:true,active:true,at:0.27,lost:18,allowFastRepair:true))
        precondition(w.feedback(0,wantsKey:false,active:false,at:0.28,lost:18,allowFastRepair:true))
        precondition(w.requiresKey && w.acknowledged == 0)
        w.sent(2,bytes:14_000,key:true,at:0.30)
        precondition(!w.feedback(0,wantsKey:true,active:false,at:0.67,lost:19,allowFastRepair:true))
        precondition(!w.feedback(0,wantsKey:true,active:false,at:1.20,lost:19,allowFastRepair:true))
        precondition(w.feedback(0,wantsKey:true,active:false,at:1.27,lost:19,allowFastRepair:true))
        w.sent(3,bytes:13_000,key:true,at:1.30)
        precondition(!w.feedback(3,wantsKey:false,active:false,at:1.36,lost:19,allowFastRepair:true))
        w.sent(4,bytes:800,key:false,at:1.4)
        w.sent(5,bytes:920,key:false,at:1.5)
        precondition(w.feedback(3,wantsKey:true,active:false,at:1.58,lost:20,allowFastRepair:true))
        w.sent(6,bytes:16_000,key:true,at:1.60)
        // Discarding only #4 and #5 cannot establish that #6 has expired.
        precondition(!w.feedback(3,wantsKey:true,active:false,at:1.86,lost:21,allowFastRepair:true))
        precondition(!w.feedback(3,wantsKey:true,active:false,at:1.88,lost:21,allowFastRepair:true))
        var acknowledged = w
        precondition(!acknowledged.feedback(6,wantsKey:false,active:false,at:1.9,lost:21,allowFastRepair:true))
        precondition(acknowledged.acknowledged == 6 && !acknowledged.blocked)
        precondition(!w.feedback(2,wantsKey:true,active:false,at:1.91,lost:22,allowFastRepair:true))
        precondition(!w.feedback(3,wantsKey:true,active:false,at:1.92,lost:21,allowFastRepair:true))
        precondition(w.feedback(3,wantsKey:false,active:false,at:1.93,lost:22,allowFastRepair:true))
        precondition(w.requiresKey && w.acknowledged == 3)
        print("PASS   UDP 首次关键帧明确丢失才提前补救，保留旧回执隔离、暂停、路径切换和退避")
    }

    static func udpProfileTest() {
        var b = VideoBudget(lightweight:true)
        var w = RelayWindow()
        b.setFast(true)
        w.setFast(true,at:0)
        precondition(b.bitrate == 8_000_000 && w.requiresKey)
        w.sent(1,bytes:23_000,key:true,at:0)
        precondition(w.blocked && !w.feedback(1,wantsKey:false,active:false,at:0.1))
        // A clean 100 ms path, 120 Hz, feedback every two pictures. Count
        // parity in the byte window, not as a second TCP serialization.
        for i in 2...1201 {
            let t = 0.1 + Double(i)/120
            let bytes = VideoPacer.wireBytes(7_500)
            let rate = VideoPacer.rate(size:7_500,idr:false,bitrate:b.bitrate)
            let duration = Double(bytes)*8/rate
            precondition(duration < 1.0/120 && !w.blocked && w.pacingDelay(at:t)==0)
            w.sent(UInt32(i),bytes:bytes,key:false,at:t)
            w.pace(start:t,end:t+duration,amount:bytes,bitrate:b.bitrate)
            b.control(t,recovering:false)
            if i >= 14 && i.isMultiple(of:2) {
                let ack = UInt32(i-12)
                precondition(!w.feedback(ack,wantsKey:false,active:false,at:t))
                b.feedback(t,sent:UInt32(i),received:ack,lost:0,relayBytes:w.bytes,ackDelay:w.ackDelay)
            }
        }
        precondition(b.bitrate == 11_000_000 && w.acknowledged == 1188)
        b.feedback(10.2,sent:1201,received:1188,lost:4)
        precondition(b.bitrate == 5_500_000)
        b.control(20.21,recovering:true)
        precondition(b.wait(at:20.26,queued:false,sendingUntil:0) > 0) // no video feedback for 10 s
        b.feedback(20.27,sent:1201,received:1188,lost:4)
        precondition(b.wait(at:20.3,queued:false,sendingUntil:0) == 0)
        precondition(b.wait(at:20.64,queued:false,sendingUntil:0) > 0)
        b.setFast(false)
        w.setFast(false,at:20.3)
        precondition(!b.fast && b.bitrate == 650_000 && w.blocked && w.bytes > RelayWindow.byteLimit)
        precondition(!w.feedback(1201,wantsKey:false,active:false,at:20.4) && !w.blocked)
        w.setFast(true,at:20.5)
        w.sent(1202,bytes:2_000,key:false,at:20.5)
        precondition(w.feedback(1201,wantsKey:true,active:false,at:20.6,lost:1))
        w.sent(1203,bytes:22_000,key:true,at:20.7)
        precondition(w.blocked && !w.feedback(1201,wantsKey:true,active:false,at:21.0,lost:1))
        precondition(w.feedback(1201,wantsKey:true,active:false,at:21.2,lost:1))
        precondition(w.requiresKey && w.bytes == 0)
        var lan = VideoBudget()
        lan.setFast(true)
        precondition(!lan.fast && lan.bitrate == 12_000_000)
        print("PASS   UDP 窗口模拟 100 ms 回执、连续 1200 帧，降码率、反馈独立、TCP 回退与关键帧重试")
    }

    static func packetBudgetTest() {
        var b = VideoBudget(lightweight:true)
        b.feedback(0,sent:1,received:0,lost:0)
        b.feedback(0.1,sent:1,received:0,lost:4)
        // Continue reporting the idle frontier during the loss cooldown.
        for idle in [0.35,0.60,0.85] { b.feedback(idle,sent:0,received:0,lost:4) }
        b.control(1,recovering:false)
        func rate(_ at:Double, _ bytes:Int = 12_000, _ size:Int = 3_100, _ idr:Bool = false) -> Int {
            b.packetBudget(at:at,outstanding:bytes,amount:size,idr:idr)
        }
        precondition(rate(1)==400_000)
        for i in 1...4 {
            let t = 0.93 + Double(i)*0.07
            b.feedback(t,sent:UInt32(i+6),received:UInt32(i),lost:4,relayBytes:14_000,ackDelay:0.27,wantsKey:i==1)
            if i<4 { precondition(rate(t)==400_000) }
        }
        precondition(rate(1.22)==640_000)
        precondition(rate(1.22,22_000)==400_000 && rate(1.22,0,6_001)==400_000)
        precondition(rate(1.22,500,1_000,true)==400_000)
        var silent = b
        silent.control(1.40,recovering:false)
        precondition(silent.packetBudget(at:1.40,outstanding:0,amount:1_200,idr:false)==400_000)
        b.feedback(1.23,sent:10,received:5,lost:4,relayBytes:14_000,ackDelay:0.35)
        precondition(rate(1.24)==400_000)
        for i in 6...8 {
            b.feedback(1.25+Double(i-6)*0.05,sent:12,received:UInt32(i),lost:4,ackDelay:0.21)
        }
        b.control(1.35,recovering:false)
        precondition(rate(1.36)==640_000)
        b.feedback(1.37,sent:12,received:8,lost:4,wantsKey:true)
        precondition(rate(1.38)==400_000)
        print("PASS   仅及时推进的回执为小预测帧提供空间，过期、拥塞、关键帧和恢复不提速")
    }

    static func deliveryPacingTest() {
        var b = VideoBudget(lightweight:true)
        b.setFast(true)
        b.control(1,recovering:false)
        b.feedback(1,sent:0,received:0,lost:0)
        func sample(_ id:UInt32, _ delay:Int, _ at:Double, _ bytes:Int = 100_000) {
            b.receive(VideoDelivery(sequence:UInt64(id),frame:id,delayMS:delay,bytes:bytes,intervalMS:200),at:at)
        }
        sample(1,0,1)
        sample(11,97,1.2)
        precondition(b.wireRate == 2_800_000 && b.encoderRate == 2_352_000)
        sample(11,500,1.5)
        sample(10,0,1.6)
        let counters = b.telemetry()
        precondition(counters.reports == 2 && counters.peakMS == 97 && b.telemetry().reports == 0)
        b.feedback(1.32,sent:11,received:11,lost:0)
        precondition(b.wait(at:1.55,queued:false,sendingUntil:0) == 0 && b.permitsRepair(at:1.55))
        precondition(b.wait(at:1.7,queued:false,sendingUntil:0) > 0 && !b.permitsRepair(at:1.7))
        sample(23,9,1.8)
        precondition(b.wireRate == 3_024_000)
        b.setFast(false)
        precondition(b.wireRate == 1_000_000)
        b.setFast(true)
        precondition(b.wireRate == 3_024_000)
        sample(24,0,10.0,68)
        precondition(b.wireRate == 3_024_000)
        let bytes = VideoPacer.wireBytes(120_000)
        let rate = VideoPacer.relayRate(bytes:bytes,idr:true,large:true,ordered:false,pace:b.wireRate)
        precondition(rate == Double(b.wireRate) && Double(bytes)*8/rate < 0.70)
        let huge = VideoPacer.wireBytes(341_000)
        let rescue = VideoPacer.relayRate(bytes:huge,idr:true,large:true,ordered:true,pace:1_000_000)
        precondition(rescue < 5_000_000 && Double(huge)*8/rescue <= 0.701)
        print("PASS   排队反馈降速、恢复探测、静置和切换保留估计，关键帧不再固定 9 Mbps")
    }

    static func repairBounds() {
        precondition(RelayKeyRepair(frame:1,size:32*VideoWire.payload,at:0)==nil)
        precondition(RelayKeyRepair(frame:1,size:VideoWire.maxSize+1,at:0)==nil)
        var cache = RelayKeyRepair(frame:17,size:65*VideoWire.payload,at:0)!
        precondition(cache.reserve(frame:16,base:0,mask:1,at:0).isEmpty)
        for base in [-64,1,Int.max,128] {
            precondition(cache.reserve(frame:17,base:base,mask:1,at:0).isEmpty)
        }
        for mask: UInt64 in [0,3,UInt64.max] {
            precondition(cache.reserve(frame:17,base:64,mask:mask,at:0).isEmpty)
        }
        precondition(cache.reserve(frame:17,base:0,mask:0x1ffff,at:0).isEmpty)
        precondition(cache.reserve(frame:17,base:0,mask:(1<<63)|1,at:0) == [0,63])
        precondition(cache.reserve(frame:17,base:64,mask:1,at:0.019).isEmpty)
        precondition(cache.reserve(frame:17,base:64,mask:1,at:0.021) == [64])
        precondition(cache.reserve(frame:17,base:0,mask:1,at:0.050) == [0])
        precondition(cache.reserve(frame:17,base:0,mask:1,at:0.075).isEmpty)
        precondition(cache.reserve(frame:17,base:0,mask:2,at:1.1).isEmpty)
        var limited = RelayKeyRepair(frame:1,size:341_000,at:0)!
        for i in 0..<7 {
            let group = limited.reserve(frame:1,base:(i/4)*64,mask:0xffff<<((i%4)*16),at:Double(i)*0.030)
            precondition(group.count == (i<6 ? 16 : 0))
        }
        var w = RelayWindow()
        w.setFast(true,at:0)
        precondition(!w.feedback(0,wantsKey:false,active:false,at:0))
        w.sent(1,bytes:341_000,key:true,at:0.30,largeKey:true)
        precondition(!w.feedback(0,wantsKey:true,active:false,at:0.59,lost:1,allowFastRepair:true))
        precondition(!w.feedback(0,wantsKey:true,active:false,at:1.29,lost:1,allowFastRepair:true))
        precondition(w.feedback(0,wantsKey:true,active:false,at:1.31,lost:1))
        w.sent(2,bytes:341_000,key:true,at:1.7,largeKey:true)
        precondition(!w.feedback(2,wantsKey:false,active:false,at:1.8) && !w.blocked)
        w.sent(3,bytes:1_000,key:false,at:1.9)
        w.sent(4,bytes:50_000,key:true,at:2,largeKey:true)
        precondition(!w.feedback(3,wantsKey:false,active:false,at:2.2) && w.blocked)
        precondition(!w.feedback(4,wantsKey:false,active:false,at:2.4) && !w.blocked)
        print("PASS   大 IDR 片号、掩码、时效、限额、旧链隔离与末片后重试")
    }

    @MainActor static func repairLoop() async throws {
        let local = LiveEndpoint(host:inet_addr("127.0.0.1"))
        var reader: Int32 = -1
        var packets = [Data]()
        let socket = try LiveSocket(local) {
            var buffer = [UInt8](repeating:0,count:1500)
            while true {
                let n = Darwin.recv(reader,&buffer,1500,0)
                if n <= 0 { return }
                packets.append(Data(buffer.prefix(n)))
            }
        }
        reader = try socket.videoDescriptor()
        defer { socket.stop(); _ = Darwin.close(reader) }
        let wire = VideoWire(key:SymmetricKey(size:.bits128),client:8,epoch:1,display:0,count:1)
        let sender = VideoSender(fd:try socket.videoDescriptor(),target:socket.local,wire:wire,lightweight:true) {}
        defer { sender.stop() }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let start = now()
        sender.control(start,recovering:false)
        sender.renew(start,received:0)
        sender.setFast(true)
        precondition(sender.encodingLimit().fast)
        sender.submit(Data(repeating:77,count:341_000),true,2772,1800)
        for _ in 0..<100 where packets.isEmpty { try await Task.sleep(nanoseconds:1_000_000) }
        guard let first = packets.first else { fatalError("未收到首片") }
        precondition(!sender.startup.sent)
        sender.setFast(false)
        sender.repair(frame:1,base:0,mask:1,at:now())
        for i in 0..<100 {
            try await Task.sleep(nanoseconds:10_000_000)
            if i == 1 { sender.control(now(),recovering:true) }
            if i == 5 { sender.setFast(true) }
            sender.renew(now(),received:0)
            if sender.startup.sent && packets.last == first { break }
        }
        let elapsed = now()-start
        precondition(elapsed > 0.25 && elapsed < 1.1 && packets.filter { $0==first }.count == 2)
        precondition(sender.deliverySample().repairs == 1)
        precondition(!sender.hasSentFrame)
        sender.renew(now(),received:1)
        precondition(sender.hasSentFrame)
        sender.repair(frame:1,base:0,mask:1,at:now())
        try await Task.sleep(nanoseconds:50_000_000)
        precondition(packets.filter { $0==first }.count == 2)
        print("PASS   341 KB 合成 IDR 回环约 \(Int(elapsed*1000)) ms，发送中请求原密文补片，收到确认后拒绝补发")
    }

    @MainActor static func main() async throws {
        deliveryPacingTest()
        repairBounds()
        try await repairLoop()
        udpIdrTest()
        udpProfileTest()
        packetBudgetTest()
        windowTest()
        adaptiveWindowTest()
        budgetTest()
        recoveryTest()
        pacingTest()
        highLatencyTest()
        bottleneck()
        relayJitter()
        let local = LiveEndpoint(host:inet_addr("127.0.0.1"))
        var receiver: LiveSocket?
        receiver = try LiveSocket(local) { receiver?.read { _,_ in } }
        guard let socket = receiver else { fatalError("回环启动失败") }
        defer { socket.stop(); receiver = nil }
        let wire = VideoWire(key:SymmetricKey(size:.bits128),client:8,epoch:1,display:0,count:1)
        let request = DispatchSemaphore(value:0)
        let sender = VideoSender(fd:try socket.videoDescriptor(),target:socket.local,wire:wire,lightweight:true) {
            request.signal()
        }
        defer { sender.stop() }
        let data = Data(repeating:0,count:128)
        let t = ProcessInfo.processInfo.systemUptime
        sender.control(t,recovering:false)
        sender.renew(t,received:0)
        sender.setFast(true)
        precondition(sender.encodingLimit().fast)
        sender.submit(data,true,32,32)
        for _ in 0..<100 {
            if sender.startup.sent { break }
            try await Task.sleep(nanoseconds:2_000_000)
        }
        precondition(sender.startup.sent && !sender.startup.acked && !sender.hasSentFrame)
        precondition(sender.encodingLimit().wait > 0)
        sender.submit(data,false,32,32)
        sender.renew(t+0.2,received:0,wantsKey:true)
        precondition(request.wait(timeout:.now()) == .timedOut)
        let first = sender.sample()
        precondition(first.0 == 1 && first.2 == 1)
        sender.renew(t+0.3,received:1)
        precondition(sender.hasSentFrame && sender.startup.acked)
        sender.setFast(false)
        precondition(!sender.encodingLimit().fast && sender.encodingLimit().bitrate == 650_000)
        sender.submit(data,false,32,32)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds:2_000_000)
            if sender.sample().0 == 1 {
                print("PASS   TL4 实际发包回环，未确认首帧不接受预测帧和指针，确认后继续")
                return
            }
        }
        fatalError("首帧确认后未继续发送")
    }
}
