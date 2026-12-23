#if LOOPBACK_TEST && VIDEO_TEST && DEVICE_TEST
import Foundation
import Darwin

// Dedicated hardware probe. No desktop capture, GUI, event posting or public
// listeners. The parent consumes the first line privately and forwards it over
// the temporary LAN listener to the one test client. Never log the invitation.
@main
struct DeviceProbe {
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private struct Frame {
        let bytes: Data
        let key: Bool
    }

    // Synthetic Annex-B access units from DeskCaptureTest.
    private static func frames(_ path: String) throws -> [Frame] {
        let bytes = try Data(contentsOf:URL(fileURLWithPath:path))
        let aud = Data([0,0,0,1,9,0xf0])
        guard bytes.starts(with:aud) else { throw LabFailure("需要 DeskCaptureTest 合成样本") }
        var output = [Frame]()
        var i = aud.count
        while i < bytes.count {
            let next = bytes.range(of:aud,in:i..<bytes.count)
            let unit = bytes.subdata(in:i..<(next?.lowerBound ?? bytes.count))
            guard unit.count > 4 && unit.starts(with:[0,0,0,1]) else {
                throw LabFailure("合成样本损坏")
            }
            output.append(Frame(bytes:unit,key:unit[4] & 31 == 7))
            guard let next else { break }
            i = next.upperBound
        }
        guard output.first?.key == true, output.contains(where:{ !$0.key }) else {
            throw LabFailure("样本需要包含关键帧和预测帧")
        }
        return output
    }

    // Times are measured where the Mac attempts to send an authenticated
    // reply. These are not arrival timestamps on Android or display latency.
    private struct Stroke {
        let id: UInt32
        let action: String
        let first: String
        let start: TimeInterval
        var last: TimeInterval
        var gaps = [Double]()
        var outcome = "incomplete"
        var previousU: Int32?
        var movesAfter31s = 0
    }
    private final class Metrics {
        var strokes = [Stroke]()
        var retries = 0
        func record(_ p: LivePacket, _ kind: LivePacket.Kind, _ time: TimeInterval) {
            if let previous = strokes.last {
                if p.stroke < previous.id || p.stroke == previous.id && previous.outcome != "incomplete" {
                    retries += 1
                    return
                }
            }
            if strokes.last?.id != p.stroke {
                let action = p.pointer.map { String(describing:$0.action) }
                    ?? (p.vertical ? "four_v" : "four_h")
                strokes.append(Stroke(id:p.stroke,action:action,first:String(describing:kind),start:time,last:time))
            } else {
                let i = strokes.count - 1
                let gap = (time-strokes[i].last)*1000
                strokes[i].gaps.append(gap)
                strokes[i].last = time
            }
            if kind == .echo, let pointer = p.pointer, pointer.action == .drag {
                // Ignore keep-alive repeats. Verify that movement really
                // reaches this host after the stationary part of a long drag.
                let i = strokes.count-1
                if time-strokes[i].start >= 31, let u = strokes[i].previousU, u != pointer.u {
                    strokes[i].movesAfter31s += 1
                }
                strokes[i].previousU = pointer.u
            }
            if kind == .aborted {
                strokes[strokes.count-1].outcome = "aborted"
            } else if kind == .finished {
                let cancelled = p.kind == .cancel || p.kind == .pointerCancel
                strokes[strokes.count-1].outcome = cancelled ? "cancelled" : "finished"
            }
        }
        func report(since t: TimeInterval) {
            func intervals(_ gaps: [Double]) -> String {
                guard !gaps.isEmpty else { return "p50_ms=- p95_ms=- max_ms=-" }
                let g = gaps.sorted()
                return String(format:"p50_ms=%.1f p95_ms=%.1f max_ms=%.1f",
                              g[(g.count*50-1)/100],g[(g.count*95-1)/100],g[g.count-1])
            }
            for s in strokes {
                let times = String(format:"first_ms=%.1f last_ms=%.1f duration_ms=%.1f",
                                   (s.start-t)*1000,(s.last-t)*1000,(s.last-s.start)*1000)
                let late = s.last-s.start >= 30 ? " moves_after_31s=\(s.movesAfter31s)" : ""
                print("STROKE id=\(s.id) type=\(s.action) first=\(s.first) result=\(s.outcome) acks=\(s.gaps.count+1) \(times) \(intervals(s.gaps))\(late)")
            }
            for (name,group) in Dictionary(grouping:strokes,by:\.action).sorted(by:{$0.key<$1.key}) {
                let gaps = group.flatMap(\.gaps)
                let duration = group.reduce(0.0) { $0+($1.last-$1.start) }
                let counts = ["finished","cancelled","aborted","incomplete"].map { status in
                    "\(status)=\(group.filter{$0.outcome == status}.count)"
                }.joined(separator:" ")
                print("GROUP type=\(name) strokes=\(group.count) \(counts) acks=\(gaps.count+group.count) active_ms=\(Int(duration*1000)) \(intervals(gaps))")
            }
        }
    }

    @MainActor static func main() async {
        do {
            try await run()
        } catch {
            fputs("FAIL  \(error.localizedDescription)\n",stderr)
            exit(1)
        }
    }

    @MainActor private static func run() async throws {
        let started = now
        let args = CommandLine.arguments
        guard args.count == 3, isatty(STDOUT_FILENO) == 0 else {
            throw LabFailure("需要合成 H.264 路径、测试机局域网地址或 mesh，以及受控输出管道")
        }
        let wan = args[2]=="mesh"
        var address = in_addr()
        if !wan {
            guard inet_pton(AF_INET,args[2],&address)==1,
                  LiveEndpoint(host:address.s_addr).isPrivate else { throw LabFailure("测试机地址无效") }
        }
        let sample = try frames(args[1])
        let burst = ProcessInfo.processInfo.environment["TOUCHLAB_PROBE_BURST"] == "1"
        let first = burst ? VideoWire.burstSample(sample[0].bytes) : sample[0].bytes
        var waitingSince: TimeInterval?
        let session = Session(preflightGesture:{ false },requestGesture:{ false })
        let metrics = Metrics()
        let host = LiveReceiver()
        host.devicePeer = wan ? nil : address.s_addr
        host.deviceReply = metrics.record
        host.start(session)
        defer { host.stop() }
        let video = host.video
        let mesh = host.mesh
        let invitation = host.invitationID
        while host.stage == .joining, now-started < 40 {
            try await Task.sleep(nanoseconds:20_000_000)
        }
        guard host.stage == .inviting, video.port == 0, !video.sharing else {
            throw LabFailure(host.stage == .off ? host.note : "测试邀请未就绪")
        }
        print(host.invitation)
        fflush(stdout)
        // A mesh peer still needs to start its helper, register and select
        // a path after receiving TL2, TL3 or TL4. Preserve the existing LAN limit.
        let pairingLimit = mesh == nil ? 30 : 50
        var deadline = now+Double(pairingLimit)
        var approved: TimeInterval?
        var beganVideo: TimeInterval?
        var lastKey: TimeInterval = 0
        var epoch: UInt32 = 0
        var index = 0, submitted = 0, deferred = 0
        var status = "limit"
        let light = wan && ProcessInfo.processInfo.environment["TOUCHLAB_RELAY_SAMPLE"] == "1"
        let tick = light ? 1.0/30 : 1.0/60
        let (width,height) = light ? (960,624) : (1920,1246)
        // Mix motion and stationary periods to exercise end-of-burst latency.
        let intermittent = ProcessInfo.processInfo.environment["TOUCHLAB_PROBE_PAUSE"] == "1"
        let outage = ProcessInfo.processInfo.environment["TOUCHLAB_PROBE_OUTAGE"] == "1"
        var droppedControl = 0, droppedVideo = 0
        var outageStart: TimeInterval?
        var outageEnded = false
        defer { LiveSocket.deviceDrop = nil }
        var refreshPending = false
        var next = now
        while now < deadline {
            guard !session.direct, !session.live, host.invitationID == invitation else {
                throw LabFailure("测试仅允许原配对预演")
            }
            if approved == nil, host.stage == .pending {
                if wan {
                    guard mesh?.ready == true, host.mesh === mesh else { throw LabFailure("私网来源不符") }
                } else if host.peer != args[2] { throw LabFailure("来源不符") }
                host.approve(invitation)
                guard host.stage == .connected, host.supportsPointer, video.port != 0 else {
                    throw LabFailure("测试机未建立双通道")
                }
                approved = now
                deadline = now+95
            }
            if host.stage == .off { status = host.deviceSentBye ? "peer_closed" : "disconnected"; break }
            if approved != nil, beganVideo == nil, video.subscribed {
                video.startTest()
                guard video.sharing else { throw LabFailure("合成视频未启动") }
                beganVideo = now
            }
            if let start = beganVideo {
                guard video.sharing else { status = "video_stopped"; break }
                // Drain the separate frame writer first. Drop incoming and
                // outgoing control/feedback packets without stalling timers.
                // Recovery uses the unmodified client and host protocol.
                if outage && !outageEnded && now-start >= 1.5 {
                    if let began = outageStart {
                        let elapsed = now-began
                        if elapsed >= 1.65 {
                            LiveSocket.deviceDrop = nil
                            outageEnded = true
                            print("OUTAGE duration_ms=\(Int(elapsed*1000)) control_drops=\(droppedControl) video_drops=\(droppedVideo)")
                        }
                    } else {
                        let videoPort = video.port
                        LiveSocket.deviceDrop = { port in
                            if port == videoPort { droppedVideo += 1 } else { droppedControl += 1 }
                        }
                        outageStart = now
                    }
                }
                if video.epoch != epoch || video.testKeyRequest != lastKey {
                    index = 0
                    refreshPending = true
                    epoch = video.epoch
                    lastKey = video.testKeyRequest
                }
                let frame = sample[index]
                let paused = intermittent && (now-start).truncatingRemainder(dividingBy:0.86) >= 0.34
                let silence = outage && !outageEnded && now-start >= 1.35
                // Isolate the first damaged picture until the phone confirms
                // its exact number and repairs. A later IDR cannot pass.
                if let pending = waitingSince {
                    if video.testBurstAck {
                        print("BURST confirmed=1 repairs_at_least=3 lost=0")
                        waitingSince = nil
                    } else if now-pending > 1.8 {
                        throw LabFailure("首帧三连丢未确认补齐")
                    }
                }
                if waitingSince == nil && !silence && (!paused || refreshPending) {
                    if video.submitTest(submitted == 0 ? first : frame.bytes,frame.key,width,height) {
                        if burst && submitted == 0 { waitingSince = now }
                        submitted += 1
                        index = (index+1) % sample.count
                        refreshPending = false
                    } else { deferred += 1 }
                }
            }
            next += tick
            let t = now
            if next <= t { next = t+tick }
            try await Task.sleep(nanoseconds:UInt64((next-t)*1e9))
        }
        let end = now
        host.stop()
        if let mesh {
            await mesh.finish()
            print(mesh.report)
        }
        guard let approved else { throw LabFailure("未能在 \(pairingLimit) 秒内配对") }
        metrics.report(since:approved)
        let elapsed = end-approved
        let duration = beganVideo.map { end-$0 } ?? 0
        print("SESSION status=\(status) connected_ms=\(Int(elapsed*1000)) video_ms=\(Int(duration*1000)) submitted=\(submitted) deferred=\(deferred) retries=\(metrics.retries) strokes=\(metrics.strokes.count)")
        fflush(stdout)
        guard submitted > 0 else { throw LabFailure("测试机没有订阅合成画面") }
    }
}
#endif
