#if LOOPBACK_TEST && VIDEO_TEST
import Foundation
import Combine
import CryptoKit
import Darwin

// No display capture or desktop control in this build. Replay the actual VT
// access units through the loopback sender and the tablet's Java receiver.
@main
struct VideoLoop {
    static func check(_ condition: @autoclosure () -> Bool,_ message: String) throws {
        if !condition() { throw LabFailure(message) }
    }

    struct Frame {
        let bytes: Data
        let key: Bool
    }

    // DeskCaptureTest writes an AUD before each callback; a file containing
    // just one raw IDR is also accepted. Preserve every slice byte for byte.
    static func read(_ file: String) throws -> [Frame] {
        let input = try Data(contentsOf:URL(fileURLWithPath:file))
        let delimiter = Data([0,0,0,1,9,0xf0])
        var start = input.starts(with:delimiter) ? delimiter.count : 0
        var frames = [Frame]()
        while start < input.endIndex {
            let next = input.range(of:delimiter,in:start..<input.endIndex)
            let unit = input.subdata(in:start..<(next?.lowerBound ?? input.endIndex))
            try check(unit.count >= 5 && unit.starts(with:[0,0,0,1]),"合成视频缺少 Annex B 起始码")
            frames.append(Frame(bytes:unit,key:unit[4] & 31 == 7))
            guard let next else { break }
            start = next.upperBound
        }
        guard let first = frames.first, first.key, first.bytes.count > VideoWire.payload else {
            throw LabFailure("合成视频首帧需带 SPS、PPS 并至少跨两个分片")
        }
        #if BURST_TEST
        frames[0] = Frame(bytes:VideoWire.burstSample(first.bytes),key:true)
        #endif
        return frames
    }

    static func budgetTest() throws {
        var flow = VideoBudget()
        flow.feedback(10,sent:0,received:0,lost:80)
        flow.control(10,recovering:false)
        try check(flow.bitrate == 12_000_000 && flow.wait(at:10,queued:false,sendingUntil:0)==0,"切屏后丢弃基线错误")
        try check(flow.wait(at:10,queued:true,sendingUntil:0)>0 && flow.wait(at:10.31,queued:false,sendingUntil:0)>0,"积压或回执停顿时仍编码")
        try check(flow.wait(at:10,queued:false,sendingUntil:10.05)>0,"关键帧刚开始发送就积压下一帧")
        try check(flow.wait(at:10,queued:false,sendingUntil:10.004)==0,"应允许在上一帧发送末尾提前编码")
        try check(flow.wait(at:10,queued:true,sendingUntil:10.004)>0,"不能连续预编码多帧")
        var burst = flow
        burst.feedback(10.2,sent:6,received:5,lost:84)
        try check(burst.bitrate == 6_000_000 && burst.wait(at:10.201,queued:false,sendingUntil:0)==0,"密集丢帧应立即减半码率且允许关键帧")
        flow.feedback(10.2,sent:5,received:4,lost:82)
        let reduced = flow.bitrate
        try check(reduced == 12_000_000*2/3,"少量丢帧应保持原降速幅度")
        var repeated = flow
        repeated.feedback(10.4,sent:12,received:8,lost:87)
        try check(repeated.bitrate == reduced,"同一轮丢帧连续降速")
        try check(flow.wait(at:10.201,queued:false,sendingUntil:0)==0,"丢帧降速不应推迟恢复关键帧")
        for n in 1...20 {
            let t = 10.2+Double(n)/5
            let count = UInt32(n+5)
            flow.control(t,recovering:false)
            flow.feedback(t,sent:count,received:count,lost:82)
        }
        try check(flow.bitrate == reduced+500_000,"稳定后应逐步恢复")
        for n in 1...20 {
            flow.feedback(14.2+Double(n)/5,sent:25,received:25,lost:82)
        }
        try check(flow.bitrate == reduced+500_000,"静止画面不应被当成持续传输")
        flow.control(18.2,recovering:true)
        try check(flow.wait(at:18.21,queued:false,sendingUntil:0)>0 && flow.bitrate < reduced+500_000,"握手未优先")
        var pacing = VideoPacer()
        for i in 0..<4 {
            let wait = pacing.delay(at:0,bytes:1188,rate:12_000_000)
            try check(i<3 ? wait==0 : wait>0.002,"连续发包超过三片")
        }
        pacing.woke(at:0.008,bytes:1188,rate:12_000_000)
        for i in 0..<3 {
            let wait = pacing.delay(at:0.008,bytes:1188,rate:12_000_000)
            try check(i<2 ? wait==0 : wait>0.002,"延迟唤醒后补发超过三片")
        }
        try check(pacing.delay(at:1,bytes:1188,rate:12_000_000)==0,"静止后仍有发包延迟")
        try check(abs(pacing.finish(at:1,bytes:1188,rate:12_000_000)-1.001584)<1e-8,"跨帧估算遗漏上一帧剩余额度")
        try check(VideoPacer.rate(size:60_237,idr:true,bitrate:burst.bitrate) <= Double(burst.bitrate)*6,"丢帧降速后关键帧突发速率未同步降低")
        let wire = VideoWire(key:SymmetricKey(size:.bits128),client:1,epoch:1,display:0,count:1)
        for (size,key) in [(1,false),(1120,false),(1121,false),(8960,false),(8961,false),(10_081,false),(60_237,true),(400_000,true),(40_000,false)] {
            let rate = VideoPacer.rate(size:size,idr:key,bitrate:4_000_000)
            var t = 2.0, bytes = 0, packets = 0, lastData = -1
            var p = VideoPacer()
            let ok = wire.fragments(Data(repeating:0,count:size),id:1,keyframe:key,width:1920,height:1080) { d,index,parity in
                t += p.delay(at:t,bytes:d.count,rate:rate)
                p.woke(at:t,bytes:d.count,rate:rate)
                bytes += d.count
                packets += 1
                if !parity { lastData = index }
                return true
            }
            let planned = Double(bytes)*8/rate
            let parts = (size-1)/VideoWire.payload+1
            try check(lastData == parts-1 && packets == parts+(parts+6)/8,"分片数或末个数据包序号不符")
            try check(bytes == VideoPacer.wireBytes(size),"发送预算没有按实际分片及校验包计费")
            try check(abs(p.finish(at:t,bytes:0,rate:rate)-2-planned)<1e-8,"实际发包进度偏离预算")
            if size == 60_237 { try check(planned <= 0.0241 && rate <= 24_000_000,"正常大小的关键帧发送耗时或峰值过高") }
            if size == 400_000 { try check(abs(planned-0.090)<1e-8,"超大关键帧应沿用原有发送时间预算") }
            if !key { try check(planned <= 1.0/60,"正常大小的预测帧发送耗时过长") }
            try check(ok && t-2 > planned-0.003 && t-2 < (key ? 0.14 : 0.04),"分片发送时间超出组帧窗口")
        }
        print("PASS   丢帧降速、持续稳定增速、空闲不增速、手势优先和大小帧分片节奏")
    }

    @MainActor static func idleRefresh() async throws {
        let local = LiveEndpoint(host:inet_addr("127.0.0.1"))
        var source: LiveSocket?
        source = try LiveSocket(local) { source?.read { _,_ in } }
        guard let sock = source else { throw LabFailure("无法建立测试回环") }
        defer { sock.stop(); source = nil }
        let wire = VideoWire(key:SymmetricKey(size:.bits128),client:8,epoch:1,display:0,count:1)
        let request = DispatchSemaphore(value:0)
        let sender = VideoSender(fd:try sock.videoDescriptor(),target:sock.local,wire:wire) { request.signal() }
        let bytes = Data(repeating:0,count:48)
        sender.renew(ProcessInfo.processInfo.systemUptime,received:0)
        sender.submit(bytes,true,32,32)
        var sent = false
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds:2_000_000)
            if sender.sample().0 == 1 { sent = true; break }
        }
        try check(sent,"模拟静止画面没有发出")
        try await Task.sleep(nanoseconds:5_000_000)
        let t = ProcessInfo.processInfo.systemUptime
        sender.renew(t,received:0)
        try check(request.wait(timeout:.now()) == .timedOut,"正常传输中过早请求关键帧")
        sender.renew(t+0.30,received:0)
        try check(request.wait(timeout:.now()) == .success,"整帧丢失后未请求刷新静止画面")
        sender.renew(t+0.60,received:1)
        try check(request.wait(timeout:.now()) == .timedOut,"已确认的静止画面不应重复刷新")
        sender.renew(t-2,received:1)
        sender.submit(bytes,true,32,32)
        try check(request.wait(timeout:.now()+0.5) == .success,"订阅到期的帧未丢弃")
        sender.stop()
        sender.renew(t,received:1)
        sender.submit(bytes,true,32,32)
        try await Task.sleep(nanoseconds:20_000_000)
        let (count,_,drops,_) = sender.sample()
        try check(count == 0 && drops == 1,"订阅到期或停止后仍然发送")
        print("PASS   静止画面末帧丢失、确认后不重复刷新、订阅过期及停止发送")
    }

    @MainActor static func main() async {
        do {
            try budgetTest()
            try await idleRefresh()
            try await runLoop()
        } catch {
            fputs("FAIL   \(error)\n",stderr)
            exit(1)
        }
    }

    @MainActor static func runLoop() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        try check(args.count == 4,"需要 Java 路径、classpath、合成视频文件和输出目录")
        let frames = try read(args[2])
        #if !POINTER_TEST
        let output = URL(fileURLWithPath:args[3],isDirectory:true).appendingPathComponent("idr-\(UUID()).h264")
        #if MESH_TEST
        defer { try? FileManager.default.removeItem(at:output) }
        #endif
        #endif
        let run = Session(preflightGesture:{ false },requestGesture:{ false })
        let host = LiveReceiver()
        let video = host.video
        #if MESH_TEST
        MeshPorts.start()
        #endif
        host.start(run)
        defer { host.stop() }
        try check(host.stage == .inviting && host.address.hasPrefix("127.0.0.1:"),host.note)
        try check(video.port == 0 && !video.sharing,"发出邀请时不得开放画面通道")
        let invitation = "TL1|\(host.address.replacingOccurrences(of:":",with:"|"))|\(host.code)\n"
        let child = Process()
        child.executableURL = URL(fileURLWithPath:args[0])
        #if POINTER_TEST
        child.arguments = ["-ea","-Djava.awt.headless=true","-cp",args[1],"dev.leo.touchlab.PointerClientProbe"]
        #else
        child.arguments = ["-ea","-Djava.awt.headless=true","-cp",args[1],"dev.leo.touchlab.VideoClientProbe",output.path]
        #if BURST_TEST
        child.arguments?.insert("-Dtouchlab.burst=true",at:1)
        #endif
        #endif
        let input = Pipe()
        child.standardInput = input
        var progress = [Double]()
        let observation = run.meter.$reading.sink { progress.append($0.fraction) }
        defer { observation.cancel() }
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        try input.fileHandleForWriting.write(contentsOf:Data(invitation.utf8))
        try input.fileHandleForWriting.close()

        let deadline = ProcessInfo.processInfo.systemUptime + 16
        let originalInvitation = host.invitationID
        var sharedPort: UInt16 = 0
        var approved = false, sharing = false
        var epoch: UInt32 = 0
        var index = 0, sent = 0
        var displays = Set<UInt32>()
        let frameTime = 1.0/60
        var next = ProcessInfo.processInfo.systemUptime
        while child.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            try check(!run.direct && !run.live,"测试仅允许预演")
            try check(host.invitationID == originalInvitation,"回环中创建了新的邀请")
            if !approved {
                try check(video.port == 0 && !video.subscribed && !video.sharing,"批准前画面通道未隔离")
                if host.stage == .pending {
                    host.approve(UUID())
                    try check(host.stage == .pending && video.port == 0 && run.record.isEmpty,"错误邀请不得批准")
                    host.approve(host.invitationID)
                    try check(host.stage == .connected && video.port > 0 && !video.sharing,"批准配对不应自动共享")
                    sharedPort = video.port
                    approved = true
                }
            }
            if approved && host.stage != .off {
                try check(host.stage == .connected && video.port == sharedPort,"配对或视频端口被替换")
            }
            if approved && !sharing && video.subscribed {
                try check(!video.sharing,"订阅不得自动开启共享")
                #if !POINTER_TEST
                if video.testViewport == nil {
                    try await Task.sleep(nanoseconds:5_000_000)
                    continue
                }
                try check(video.testViewport == VideoViewport(width:2880,height:1800,hz:144),
                          "终端像素或刷新率与安卓上报不符")
                print("PASS   Android → Mac 终端尺寸上报 2880×1800 @ 144 Hz")
                #endif
                video.startTest()
                try check(video.sharing,"未能启动合成画面")
                sharing = true
            }
            if sharing && video.sharing {
                if epoch != video.epoch { epoch = video.epoch; index = 0 }
                let frame = frames[index]
                if video.submitTest(frame.bytes,frame.key,1920,1246) {
                    displays.insert(epoch)
                    index = (index+1) % frames.count
                    sent += 1
                }
            }
            next += frameTime
            let now = ProcessInfo.processInfo.systemUptime
            if next <= now { next = now + frameTime }
            try await Task.sleep(nanoseconds:UInt64((next-now)*1e9))
        }
        try check(!child.isRunning,"视频回环超时")
        try check(child.terminationStatus == 0 && displays.count == 2 && sent >= 4,"丢包恢复、切屏或三指回执异常")
        try await Task.sleep(nanoseconds:120_000_000)
        try check(host.stage == .off && !run.running && !run.direct && !run.live,"断开后未清理预演")
        try check(video.port == 0 && !video.subscribed && !video.sharing,"断开后画面通道仍活跃")
        #if POINTER_TEST
        let steps = host.previewSteps
        try check(run.record.filter { $0.contains("预演 · 平板") && $0.contains("横向完成") }.count == 1,"混合手势中的三指切换丢失")
        try check(steps.filter { $0.action == .scroll && $0.phase == .begin }.count == 1 &&
                  steps.filter { $0.action == .magnify && $0.phase == .begin }.count == 1,"三指分批落下时误触双指手势")
        func near(_ point: CGPoint, _ x: Double, _ y: Double) -> Bool {
            abs(point.x - x) < 0.05 && abs(point.y - y) < 0.05
        }
        let clicks = steps.filter { $0.action == .click }
        try check(clicks.count == 3 && steps[0].action == .click && steps[1].action == .click &&
                  near(clicks[0].point,378,294.6) && near(clicks[1].point,1134,491) &&
                  near(clicks[2].point,-1280,600),"丢失回执后点按重复、恢复后操作缺失或两屏坐标错误")
        print("PASS   第一次点按只执行一次，恢复后的新点按和切屏后点按各执行一次")
        let moves = steps.filter { $0.action == .move }
        try check(moves.last.map { near($0.point,907.2,392.8) } == true,"移动终点错误")
        let up = steps.filter { $0.action == .up }
        try check(steps.filter { $0.action == .down }.count == 2 && up.count == 2 && !host.pointing,"拖动按下与释放不配对")
        try check(up[0].phase == .end && near(up[0].point,1058.4,491) && up[1].phase == .cancel,"拖动松手或断开清理错误")
        let scroll = steps.filter { $0.action == .scroll }
        try check(scroll.allSatisfy { near($0.point,756,589.2) } && abs(scroll.reduce(0){ $0+$1.dx } + 120.96) < 0.05 &&
                  abs(scroll.reduce(0){ $0+$1.dy } - 196.4) < 0.05,"滚动方向、位置或累计错误")
        let pinch = steps.filter { $0.action == .magnify }
        try check(pinch.allSatisfy { near($0.point,604.8,491) } && abs(pinch.reduce(1){ $0*(1+$1.dx) } - 1.5) < 0.0001,"缩放中心或比例错误")
        print("PASS   双屏坐标、终点、两次按下与释放、滚动累计、锚点和 1.5 倍缩放")
        #else
        let restored = try Data(contentsOf:output)
        try check(restored == frames[0].bytes,"纠错后的首帧与原始 IDR 不一致")
        let actions = run.record.reversed().filter { $0.contains("预演 · 平板") && $0.contains("终点") }
        try check(actions.count == 2 && actions[0].contains("横向完成") && actions[1].contains("横向取消"),"预演终态记录异常")
        try check(progress.contains { $0 < -0.4 } && progress.contains { $0 > 0.4 },"缺少三指中间进度")
        for row in actions { print("PASS   \(row)") }
        print("PASS   回环提交 \(sent) 帧，首个 IDR \(restored.count) 字节逐字节一致，切屏及断开清理通过")
        #endif
    }
}
#endif
