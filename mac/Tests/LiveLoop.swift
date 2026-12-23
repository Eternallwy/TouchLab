#if LOOPBACK_TEST
import Foundation
import AppKit
import CryptoKit
import Combine

@main
struct LiveLoop {
    static func check(_ condition: @autoclosure () -> Bool, _ msg: String) {
        if !condition() { fputs("FAIL  \(msg)\n", stderr); exit(1) }
    }
    static func logic() throws {
        let key = SymmetricKey(size:.bits128)
        let sample = LivePacket(kind:.active,axis:1,client:222,seq:1,ack:12,stroke:1,position:42000)
        let data = try sample.encrypted(key)
        check(LivePacket.fromClient(data,key:key) == sample,"回读")
        check(LivePacket.fromClient(Data(data.dropLast()),key:key) == nil,"长度检查")
        var calls = [Step]()
        let sink: LiveStroke.Sink = { step,_,_ in calls.append(step); return true }
        var s = LiveStroke()
        func event(_ id: UInt32,_ kind: LivePacket.Kind,_ pos:Int32,_ t:Double) -> LivePacket.Kind {
            s.handle(LivePacket(kind:kind,axis:1,client:1,seq:42,stroke:id,position:pos),at:t,sink:sink)
        }
        check(event(1,.end,77000,0) == .aborted && calls.isEmpty,"仅终点")
        check(event(1,.active,90000,0.01) == .aborted && calls.isEmpty,"乱序旧帧")
        check(event(2,.active,50000,0.02) == .echo,"半程")
        check(event(2,.active,50000,0.2) == .echo && calls.count == 2,"停住")
        check(event(2,.cancel,0,0.3) == .finished && calls == [.begin,.update,.update,.cancel],"回拉")
        check(event(2,.cancel,0,0.31) == .finished && calls.count == 4,"重发确认")
        check(event(3,.active,-80000,0.4) == .echo && s.expire(0.76,sink),"失联")
        check(event(3,.end,-80000,0.77) == .aborted && calls.last == .cancel,"延迟到达的松手")
        check(event(4,.active,12000,0.8) == .echo && event(4,.end,72000,0.85) == .finished,"补最后一帧")
        check(event(5,.active,20000,0.9) == .echo && event(5,.end,30000,0.95) == .aborted,"阈值")
        check(event(6,.active,17000,1) == .echo && event(6,.end,-78000,1.1) == .aborted,"跨过起点")
        check(event(7,.active,50000,1.2) == .echo && event(8,.active,-55000,1.28) == .echo,"上一轮缺结尾")
        check(event(7,.end,90000,1.3) == .aborted && s.current == 8,"迟到的上一轮")
        check(event(8,.end,-57000,1.4) == .finished && calls.filter{$0 == .end}.count == 2,"正常完成")
        s.reject(9)
        check(event(9,.active,65000,1.5) == .aborted,"模式切换")
        print("PASS   绝对进度、丢帧、乱序、回拉、断线、迟到松手、重复结束与模式隔离")
    }

    @MainActor static func main() async throws {
        try logic()
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 2 else { throw LabFailure("请从 tools/android/live-test.sh 启动") }
        let run = Session(preflightGesture:{ false },requestGesture:{ false })
        let host = LiveReceiver()
        #if MESH_TEST
        MeshPorts.start()
        #endif
        host.start(run)
        check(host.stage == .inviting && host.address.hasPrefix("127.0.0.1:"),host.note)
        check(host.qr != nil, "无法创建二维码")
        guard let image = host.qr?.tiffRepresentation, let rep = NSBitmapImageRep(data:image),
              let png = rep.representation(using:.png,properties:[:]) else { throw LabFailure("生成测试二维码失败") }
        let child = Process()
        child.executableURL = URL(fileURLWithPath:args[0])
        child.arguments = ["-ea","-Djava.awt.headless=true","-cp",args[1],"dev.leo.touchlab.LiveQrProbe"] + args.dropFirst(2)
        let input = Pipe()
        child.standardInput = input
        var seen = [Double]()
        let observer = run.meter.$reading.sink { value in seen.append(value.fraction) }
        try child.run()
        try input.fileHandleForWriting.write(contentsOf:png)
        try input.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + Double(18 + 31 * (args.count-2))
        var approved = false
        while child.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            if host.stage == .pending && !approved {
                try await Task.sleep(nanoseconds:450_000_000)
                host.approve(UUID())
                check(host.stage == .pending && run.record.isEmpty && !run.running,"未批准前隔离")
                host.approve(host.invitationID)
                #if MESH_TEST
                if host.video.port == 0 && child.isRunning { child.terminate() }
                check(host.video.port != 0, "预演视频端口映射失败")
                #endif
                approved = true
            }
            check(!run.direct && !run.live,"不得实测")
            try await Task.sleep(nanoseconds:10_000_000)
        }
        guard !child.isRunning else { child.terminate(); throw LabFailure("超时") }
        try await Task.sleep(nanoseconds:120_000_000)
        observer.cancel()
        check(child.terminationStatus == 0 && approved,"跨平台握手及传输")
        check(!run.running && !run.direct && host.stage == .off,"断线清理")
        let actions = run.record.filter { $0.contains("平板") && $0.contains("终点") }
        if args.count == 3 && args.last == "--recovery" {
            check(actions.count == 2 && actions.filter { $0.contains("横向完成") }.count == 1
                  && actions.filter { $0.contains("横向取消") }.count == 1, "丢失终点与回执后只能各结束一次")
        } else {
            check(actions.count == (args.count == 2 ? 5 : args.count-2),"Mac 终态记录数量 \(actions.count)")
        }
        check(seen.count >= 5 && seen.contains(where:{ abs($0) > 0.05 && abs($0) < 0.5 }),"手势中间进度")
        for row in actions.reversed() { print("PASS   \(row)") }
        print("PASS   Mac 邀请二维码 → Java 识别 → UDP 回环 → Mac 预演 → 平板回执，\(seen.count) 次进度通知，已断开")
    }
}
#endif
