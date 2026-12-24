import Foundation
import CoreGraphics
import Combine

@main struct TestMain {
    @MainActor private static func checkTablet(_ check: (Bool,String) -> Void) {
        var route = SwipeRoute(target:9,approved:[8,9])
        check(route.handling([9,8],separate:true,vertical:false) == .observeSpaces, "first horizontal swipe")
        check(route.handling([8,9],separate:true,vertical:true) == .direct, "Mission Control was blocked")
        for vertical in [false,true] {
            check(route.handling([8,9],separate:false,vertical:vertical) == .denied, "coupled Spaces allowed")
            check(route.handling([8,9,10],separate:true,vertical:vertical) == .denied, "unapproved display allowed")
            check(route.handling([8,10],separate:true,vertical:vertical) == .denied, "changed layout allowed")
            check(SwipeRoute(target:8,approved:[8]).handling([8],separate:false,vertical:vertical) == .direct,
                  "single screen regressed")
        }
        check(route.observe([]) == .unchanged && route.handling([8,9],separate:true,vertical:false) == .observeSpaces,
              "edge or cancellation blocked retry")
        check(route.observe([9]) == .onTarget && route.handling([8,9],separate:true,vertical:true) == .direct
              && route.handling([8,9],separate:true,vertical:false) == .observeSpaces,
              "horizontal and vertical swipes interfered")
        check(route.observe([8,9]) == .offTarget && route.handling([8,9],separate:true,vertical:false) == .denied
              && route.handling([8,9],separate:true,vertical:true) == .denied, "coupled switch did not stop gestures")
        let other = SwipeRoute(target:8,approved:[8,9])
        check(other.handling([8,9],separate:true,vertical:false) == .observeSpaces, "previous screen disabled next screen")
        print("PASS   切屏即用、调度中心与横滑连续操作、边界重试、未授权屏与异屏误切保护")

        var paced = TabletDisplayPacer()
        check(paced.immediate(0.1,after:0,at:1), "first sample delayed")
        check(!paced.immediate(0.3,after:0.1,at:1.001) && !paced.immediate(0.2,after:0.1,at:1.003),
              "sent a sub-frame burst")
        check(paced.tick(at:1.008) == 0.2 && paced.tick(at:1.009) == nil, "lost reversal or repeated update")
        check(!paced.immediate(0.45,after:0.2,at:1.010) && paced.immediate(0.5,after:0.2,at:1.015)
              && paced.tick(at:1.016) == nil, "stale position overtook newer input")
        check(!paced.immediate(0.7,after:0.5,at:1.017) && paced.tick(at:1.038) == nil, "played delayed input")
        check(paced.immediate(-0.2,after:0,at:2) && !paced.immediate(-0.3,after:-0.2,at:2.002), "negative progress lost")
        paced = TabletDisplayPacer()
        check(paced.tick(at:2.008) == nil, "pending sample survived retirement")
        for sign in [-1.0,1.0] {
            paced = TabletDisplayPacer()
            let posted = sign*0.2
            check(paced.immediate(posted,after:0,at:3)
                  && !paced.immediate(sign*0.4,after:posted,at:3.002), "expected a pending move")
            check(paced.immediate(posted,after:posted,at:3.004) && !paced.waiting
                  && paced.tick(at:3.005) == nil, "a return to the posted position consumed a refresh")
            check(paced.immediate(sign*0.3,after:posted,at:3.006), "empty refresh delayed real motion")
        }
        let pad = Session(preflightGesture: { false }, requestGesture: {
            fatalError("remote input requested permission")
        })
        let zero = CGPoint.zero
        let left = CGRect(x:-1921,y:-181,width:1921,height:1081)
        let right = CGRect(x:0,y:0,width:1512,height:982)
        check(!pad.tablet(.begin,0,vertical:false,target:.null), "invalid screen accepted")
        check(pad.tablet(.begin,0.1,vertical:false,target:left), "targeted horizontal begin")
        check(pad.tablet(.update,0.9,vertical:false), "targeted horizontal sample")
        check(!pad.tablet(.end,1,vertical:false,target:right) && !pad.running,
              "gesture migrated to another screen")
        check(pad.tablet(.begin,0,vertical:true,target:left) &&
              pad.tablet(.update,-0.7,vertical:true,target:left) &&
              pad.tablet(.end,-0.8,vertical:true), "targeted vertical release")
        check(tl_swipe_at(1,1,0,0,0,.nan,100) == 1, "invalid global point accepted")
        check(!pad.tablet(.update,0.7,vertical:false) && !pad.tablet(.end,1,vertical:false), "unmatched packet")
        check(!pad.tablet(.begin,.nan,vertical:false) && !pad.running, "invalid start")
        for vertical in [false,true] {
            for direction in [-1.0,1.0] {
                pad.flipped = direction < 0
                check(pad.tablet(.begin,0,vertical:vertical), "no tablet gesture")
                check(pad.tabletRunning && !pad.playing && pad.tabletVertical == vertical, "axis/source")
                check(pad.tablet(.update,direction*0.52,vertical:vertical), "tablet update")
                let count = pad.frames
                for _ in 0..<8 {
                    pad.checkTimeout(buttonDown:false)
                    check(pad.tablet(.update,direction*0.52,vertical:vertical), "hold")
                }
                check(!pad.press(at:zero,span:100), "local pointer overrode tablet")
                pad.move(-80,span:100)
                pad.release()
                pad.play(.example(right:false,commit:true))
                check(pad.tabletRunning && pad.frames == count && pad.fraction == direction*0.52, "tablet hold lost")
                check(pad.tablet(.cancel,0,vertical:vertical), "return")
                check(!pad.running && !pad.live && pad.label == "取消" && pad.detail.contains("终点 0%"), "tablet retreat")
                check(pad.record.first?.contains("预演 · 平板 · " + (vertical ? "纵向" : "横向")) == true, "tablet record")
                check(pad.tablet(.begin,0,vertical:vertical) && pad.tablet(.end,direction*0.5,vertical:vertical),
                      "lost final sample")
                check(pad.label == "完成" && pad.detail.contains("终点 \(Int(direction*50))%"), "wrong tablet endpoint")
                check(!pad.tablet(.end,direction,vertical:vertical) && !pad.running, "duplicate end")
            }
        }
        for (step,amount,axis) in [(Step.update,-0.5,false),(.end,0.49,false),(.end,1.1,false),
                                   (.update,Double.infinity,false),(.update,0.6,true)] {
            check(pad.tablet(.begin,0.8,vertical:false), "test start")
            check(!pad.tablet(step,amount,vertical:axis) && !pad.running && pad.label == "取消", "unsafe terminal")
        }
        check(pad.tablet(.begin,0.9,vertical:false), "disconnect start")
        pad.disconnectTablet()
        check(!pad.tabletRunning && pad.label == "取消" && !pad.live && !pad.direct &&
              !pad.tablet(.end,0.9,vertical:false), "disconnect committed or resumed")
        pad.resetSurface()
        check(pad.frames == 0 && pad.press(at:zero,span:100), "local mode unavailable")
        check(!pad.tablet(.begin,0,vertical:false), "tablet overrode a pointer")
        pad.lift(at:CGPoint(x:85,y:0))
        check(pad.label == "完成" && pad.record.first?.contains("拖动") == true, "local recovery")
        // Permission is mocked. Never send a packet or a desktop event while armed.
        let armed = Session(preflightGesture: { true })
        armed.toggle()
        check(armed.direct, "failed to exercise disarm")
        armed.disconnectTablet()
        check(!armed.direct && !armed.live, "tablet control survived disconnect")
        print("PASS   平板预演横纵滑、停住回拉、松手补帧、拒绝异常进度、本机输入隔离、断开取消")
    }

    @MainActor static func main() async throws {
        func check(_ ok: Bool, _ msg: String) { if !ok { fatalError(msg) } }
        let standard = "0\tbegin\t0\n120\tupdate\t-0.6\n190\tend\t-0.7\n"
        let valid = try Trace.parse(standard)
        check(valid.duration == 190 && valid.samples.count == 3, "parse")
        let broken = ["", "0\tbegin\t0", standard+standard,
                      "0\tbegin\t0\n1\tupdate\t1\n1\tcancel\t0",
                      "0\tbegin\t0\n1\tupdate\t0.4\n20\tend\t0.3",
                      "0\tbegin\t0\n2\tupdate\t0.3\n4\tend\t-1",
                      "0\tbegin\t0\n2\tupdate\tinf\n4\tend\t1",
                      "0\tbegin\t0\n2\tupdate\tnan\n4\tend\t1",
                      "0\tbegin\t0\n2\tupdate\t1.001\n4\tend\t1",
                      "0\tbegin\t0\n2\tupdate\t1\n30001\tend\t1",
                      "1\tbegin\t0\n2\tupdate\t1\n4\tend\t1",
                      "0\tbegin\t0\n2\tbegin\t0\n4\tcancel\t0"]
        for s in broken { check((try? Trace.parse(s)) == nil, "malformed input accepted") }
        print("PASS   轨迹解析与 \(broken.count) 种非法输入")
        var g = DragTrack()
        check(g.move(offset: 1,span: 80) == nil && g.release(interrupted: false) == nil,"accidental tap")
        for dir in [-1.0,1.0] {
            check(g.move(offset: 50*dir, span: 100) == dir*0.5,"half")
            check(g.move(offset: 50*dir, span: 100) == dir*0.5,"hold")
            check(g.move(offset: -50*dir, span: 100) == 0 && g.release(interrupted:false) == .cancel,"reverse")
            check(g.release(interrupted:false) == nil,"duplicate up")
            check(g.move(offset: 120*dir,span:100) == dir && g.release(interrupted:true) == .cancel,"interrupted")
            check(g.move(offset: 70*dir,span:100) == 0.7*dir && g.release(interrupted:false) == .end,"finish")
        }
        print("PASS   拖动、停住、反向、跨原点、抬手、取消和中断")
        for sign in [false,true] {
            for finish in [false,true] {
                let ex=Trace.example(right:sign,commit:finish)
                if finish {
                    let pairs = zip(ex.samples,ex.samples.dropFirst())
                    check(ex.duration == 308 && pairs.allSatisfy { a, b in
                        (1...9).contains(b.ms-a.ms) && abs(b.position) >= abs(a.position)
                    }, "full swipe paused or reversed")
                    check(ex.samples.last?.position == (sign ? 1 : -1), "full swipe distance")
                } else {
                    let hold=ex.samples.filter { (600...1600).contains($0.ms) }
                    check(hold.count==2 && hold.allSatisfy{ abs($0.position)==0.5 },"stay")
                }
                check(ex.samples.last?.step == (finish ? .end : .cancel),"final phase")
            }
        }
        check(tl_swipe(1,1,Double.nan,0,0)==1,"invalid amount")
        check(tl_swipe(1,3,0,0,0)==1 && tl_swipe(5,2,0,0,0)==1,"invalid gesture")
        let n = try DockBridge.check()
        checkTablet(check)
        print("PASS   \(DockBridge.version)  本地事件构造与读回 \(n) 次，未向系统发送手势")
        // Synthetic traces stay in screen coordinates. Only mapped output is sent to Dock.
        for down in [false,true] {
            for commit in [false,true] {
                let samples = Trace.example(right:down,commit:commit).samples
                for modern in [false,true] {
                    for vertical in [false,true] {
                        var started = false
                        let output = samples.compactMap { p in
                            let frame = DockBridge.frame(p.step,p.position,vertical:vertical,started:started,modern:modern)
                            if frame != nil { started = true }
                            return frame
                        }
                        let transformed = modern && vertical
                        let expected = samples.dropFirst(transformed ? 1 : 0)
                        check(output.count == expected.count && output.first?.step == .begin
                              && output.filter { $0.step == .begin }.count == 1, "missing or duplicate Began")
                        for (input, frame) in zip(expected,output) {
                            let step: Step = input.ms == expected.first?.ms ? .begin : input.step
                            check(frame.step == step && frame.progress == (transformed ? -input.position : input.position),
                                  "transformed drag sign or phase")
                        }
                        if transformed {
                            check((down ? -1.0 : 1.0) * output[0].progress > 0, "vertical Began has wrong sign")
                        }
                    }
                }
            }
        }
        for step in [Step.begin, .update, .cancel, .end] {
            check(DockBridge.frame(step,0,vertical:true,started:false,modern:true) == nil, "event before movement")
        }
        let drag = Session()
        drag.vertical = true
        drag.play(.example(right:false,commit:true))
        drag.stop()
        check(!drag.running && drag.frames == (tl_modern() == 1 ? 0 : 2), "early vertical cancellation")
        for inverted in [false,true] {
            drag.flipped = inverted
            drag.move(-40,span:100)
            check(drag.frames == (tl_modern() == 1 ? 1 : 2) && drag.fraction == -0.4, "vertical first movement")
            drag.move(-12,span:100)
            drag.release()
            check(!drag.running && drag.label == "取消", "vertical drag reversal")
        }
        drag.vertical = false
        check(drag.frames == 0 && drag.fraction == 0 && drag.label == "等待拖动", "stale counts on axis change")
        print("PASS   纵向第一帧、上下方向、回拉和完成、移动前停止、切换方向清零、横向与旧版事件不变")
        for path in CommandLine.arguments.dropFirst() {
            let example = try Trace.fromFile(URL(fileURLWithPath:path))
            for p in example.samples { try DockBridge.event(p.step,p.position) }
            print("PASS   \(URL(fileURLWithPath:path).lastPathComponent)   \(example.samples.count) 条，\(example.duration) ms，\(example.samples.last!.step.name) · 仅构造")
        }
        func gesturePane(_ major:Int, _ minor:Int) -> String {
            GestureAccessError.pane(for: OperatingSystemVersion(majorVersion:major,minorVersion:minor,patchVersion:0))
        }
        check(gesturePane(26,0) == "辅助功能" && gesturePane(27,2) == "设备控制与数据访问"
              && gesturePane(27,3) == "系统与App保护覆盖" && gesturePane(27,4) == gesturePane(27,3), "gesture settings path")
        var gestureAllowed = false, gestureRequests = 0
        let gate = Session(preflightGesture: { gestureAllowed },
                           requestGesture: { gestureRequests += 1; return false })
        gate.recheckGestureAccess()
        check(!gate.direct && !gate.needsGestureAccess && gestureRequests == 0, "no prompt at launch")
        gate.toggle()
        gate.move(-60,span:100)
        gate.release()
        check(!gate.direct && !gate.live && gate.needsGestureAccess, "rehearsal hid permission hint")
        gate.toggle()
        gate.recheckGestureAccess()
        check(gestureRequests == 1 && gate.needsGestureAccess, "repeated gesture permission prompt")
        gestureAllowed = true
        gate.recheckGestureAccess()
        check(!gate.needsGestureAccess && !gate.direct && !gate.running, "recheck armed live mode")
        gate.toggle()
        check(gate.direct && !gate.running && gestureRequests == 1, "manual enable after grant")
        gate.toggle()
        check(!gate.direct, "manual exit after grant")
        gate.toggle()
        gestureAllowed = false
        gate.tabletAccessLost()
        gate.toggle()
        check(!gate.direct && !gate.live && gate.needsGestureAccess && gestureRequests == 1,
              "revoked tablet access must return to preview without a second prompt")
        let immediate = Session(preflightGesture: { gestureAllowed },
                                requestGesture: { gestureAllowed = true; return true })
        immediate.toggle()
        check(!immediate.direct && !immediate.needsGestureAccess && !immediate.running, "prompt armed live mode")
        print("PASS   手势权限分版本提示、预演保留提示、避免重复请求、授权后仍需手动开启")
        let session = Session()
        let emptyReport = session.reportText("\nmasks\n")
        check(emptyReport.contains("v\(labVersion)") && emptyReport.contains("没有手势或输入操作记录")
              && emptyReport.hasSuffix("本机检查（执行顺序）\nmasks"), "separate probe-only report")
        check(!session.direct, "always open in rehearsal mode")
        let pointer = Session()
        let origin = CGPoint(x:-420,y:810)
        func location(_ dx:Double, _ dy:Double = 0) -> CGPoint { CGPoint(x:origin.x+dx,y:origin.y+dy) }
        check(!pointer.press(at:origin,span:0) && !pointer.press(at:origin,span:.nan), "invalid travel length")
        check(pointer.press(at:origin,span:286.26), "press on secondary display")
        pointer.lift(at:location(2))
        check(!pointer.trackingPointer && pointer.frames == 0, "click emitted gesture")
        for dir in [-1.0,1.0] {
            check(pointer.press(at:origin,span:286.26), "new drag")
            pointer.drag(to:location(-5*dir))
            pointer.drag(to:location(40*dir))
            check(abs(pointer.pointerTravel-40*dir) < 0.001, "initial wobble locked out reversal")
            pointer.drag(to:location(142*dir))
            check(pointer.meter.reading.percent == Int(49*dir), "display indicates completion before threshold")
            let count = pointer.frames
            for _ in 0..<12 { pointer.drag(to:location(142*dir)) }
            check(pointer.frames == count, "hold repeated updates")
            pointer.lift(at:location(145*dir))
            check(!pointer.trackingPointer && !pointer.running && pointer.label == "完成"
                  && pointer.frames == count+2 && pointer.fraction == 0, "lost release position or stale slider")
            check(pointer.press(at:origin,span:100), "next press")
            pointer.drag(to:location(85*dir))
            pointer.lift(at:location(35*dir))
            check(pointer.label == "取消" && pointer.fraction == 0, "final retreat incorrectly committed")
            check(pointer.press(at:origin,span:100), "start fast flick")
            pointer.lift(at:location(50*dir))
            check(pointer.label == "完成" && !pointer.running, "press/release within one display refresh")
        }
        pointer.vertical = true
        check(pointer.press(at:origin,span:100), "vertical press")
        pointer.drag(to:location(20,60))
        check(pointer.fraction == -0.6 && pointer.pointerTravel == -60, "screen y must point up")
        pointer.stop()
        let stopped = pointer.frames
        pointer.drag(to:location(40,85))
        pointer.lift(at:location(90,90))
        check(pointer.frames == stopped && !pointer.trackingPointer && !pointer.running && pointer.label == "取消",
              "late mouse-up restarted interrupted gesture")
        pointer.vertical = false
        check(pointer.press(at:origin,span:100), "queued release")
        pointer.drag(to:location(44))
        pointer.checkTimeout(buttonDown:false)
        pointer.lift(at:location(53))
        check(pointer.label == "完成" && !pointer.running, "watchdog beat queued mouseUp")
        check(pointer.press(at:origin,span:100), "lost release")
        pointer.drag(to:location(80))
        pointer.checkTimeout(buttonDown:false)
        pointer.checkTimeout(buttonDown:false)
        check(pointer.label == "取消" && !pointer.running && !pointer.trackingPointer, "lost mouseUp did not cancel")
        check(pointer.record.first?.contains("未收到松手事件") == true, "lost release has no cause")
        // Reproduce a 100% horizontal drag whose release was visible to AppKit,
        // but whose final mouseUp never arrived at the original view.
        func releasing(_ held:Double, _ lifted:Double, gap:Double = 0.01) -> Session {
            let s = Session()
            check(s.press(at:origin,span:100), "initial press")
            s.samplePointer(at:location(held),buttonDown:true,active:true,now:1.0-gap)
            s.samplePointer(at:location(lifted),buttonDown:false,active:true,now:1.0)
            s.samplePointer(at:location(lifted),buttonDown:false,active:true,now:1.01)
            check(s.running, "did not leave time for queued mouseUp")
            return s
        }
        for sign in [-1.0,1.0] {
            let s = releasing(100*sign,100*sign)
            s.checkTimeout(buttonDown:false)
            s.samplePointer(at:location(0),buttonDown:false,active:true,now:1.033)
            check(!s.running && !s.trackingPointer && s.label == "完成" &&
                  s.record.first?.contains("连续确认松手") == true &&
                  s.record.first?.contains("终点 \(Int(100*sign))%") == true, "release not recovered")
            let count = s.frames
            s.lift(at:origin)
            s.checkTimeout(buttonDown:false)
            check(s.frames == count && s.record.count == 1, "late duplicate end")
        }
        for (held,up) in [(100.0,49.0),(-100,0),(100,-100),(-49,-100)] {
            let s = releasing(held,up)
            s.samplePointer(at:location(100),buttonDown:false,active:true,now:1.033)
            check(s.label == "取消" && s.detail.contains("松手位置未确认"), "unconfirmed end was accepted")
        }
        let queued = releasing(-100,-100)
        queued.lift(at:origin)
        check(queued.label == "取消" && queued.detail.contains("正常松手"), "real retreat lost priority")
        let stale = releasing(-100,-100,gap:0.2)
        stale.samplePointer(at:location(-100),buttonDown:false,active:true,now:1.033)
        check(stale.label == "取消", "stale sample after a stall")
        let focus = releasing(-100,-100)
        focus.samplePointer(at:location(-100),buttonDown:false,active:false,now:1.033)
        check(focus.label == "取消" && focus.detail.contains("失焦"), "focus loss committed")
        let repeated = releasing(-100,-100)
        repeated.samplePointer(at:location(-100),buttonDown:true,active:true,now:1.033)
        check(repeated.label == "取消" && repeated.detail.contains("再次按下"), "second press completed previous drag")
        for reason: GestureFinish in [.stopped,.focus,.inactive,.closing,.removed,.sleep,.timeLimit] {
            let s = releasing(-100,-100)
            s.stop(reason)
            s.samplePointer(at:location(-100),buttonDown:false,active:true,now:1.033)
            s.lift(at:location(-100))
            check(s.label == "取消" && s.record.count == 1 && s.detail.contains(reason.rawValue), "interrupt lost")
        }
        let verticalOnly = Session()
        verticalOnly.vertical = true
        check(verticalOnly.press(at:origin,span:100), "missing press")
        verticalOnly.samplePointer(at:location(0,100),buttonDown:true,active:true,now:1)
        for t in [1.01,1.05] {
            verticalOnly.samplePointer(at:location(0,100),buttonDown:false,active:true,now:t)
        }
        check(verticalOnly.running, "recovery changed vertical behavior")
        verticalOnly.lift(at:location(0,100))
        check(verticalOnly.label == "完成", "vertical release failed")
        print("PASS   横向满程丢失松手事件、正常抬起优先、迟到事件、回拉、失焦、超时、休眠和停止")
        // Global x uses the same origin on the negative-coordinate display.
        // The old converted window point may jump to the opposite side mid-swipe.
        for dir in [-1.0,1.0] {
            func released(_ held: Double, _ screen: Double, _ window: Double, _ event: Double,
                          useHeld: Bool = false, delay: Double = 0.005) -> Session {
                let s = Session()
                check(!s.useHeldFrame, "comparison mode enabled on launch")
                s.useHeldFrame = useHeld
                check(s.press(at:origin,span:100), "press for moving window")
                s.samplePointer(at:location(held*dir),buttonDown:true,active:true,now:1)
                s.mouseReleased(screen:location(screen*dir),window:location(window*dir),
                                eventX:location(event*dir).x,timestamp:1.01,now:1.01+delay)
                check(!s.trackingPointer && !s.running && !s.direct && s.fraction == 0, "bad release state")
                return s
            }
            let full = released(100,100,0,0)
            check(full.label == "完成" && full.frames == 3 && full.detail.contains("采用屏幕")
                  && full.record.first?.contains("窗口换算 0.0%") == true, "window reset committed value")
            let crossed = released(100,100,-80,-80)
            check(crossed.label == "完成", "window crossed the anchor during real motion")
            let back = released(100,0,100,100)
            check(back.label == "取消" && back.detail.contains("终点 0%"), "true retreat overridden by window or peak")
            check(back.record.first?.contains("按住峰值 \(Int(dir*100)).0%") == true, "lost peak on retreat")
            check(back.press(at:origin,span:100), "new press after release report")
            back.lift(at:location(65))
            check(!back.detail.contains("窗口换算") && back.label == "完成", "old readings leaked into next gesture")
            check(released(100,-5,100,100).label == "取消", "true crossing must retract")
            check(released(48,50,0,0).label == "完成", "screen threshold lost")
            check(released(51,49,100,100).label == "取消", "subthreshold gesture committed")
            let comparison = released(100,0,0,0,useHeld:true)
            check(comparison.label == "完成" && comparison.detail.contains("采用前一帧"), "held comparison")
            check(released(40,97,97,97,useHeld:true).label == "取消", "held comparison ignored retreat")
            check(released(100,100,100,0,useHeld:true,delay:0.2).label == "取消", "stale held comparison")
            let quick = released(0,0,0,53)
            check(quick.label == "完成" && quick.detail.contains("采用事件"), "rapid flick lost")
            check(released(0,100,100,0).frames == 0, "click became a swipe after free pointer movement")
            check(released(88,0,0,88,delay:0.2).label == "完成", "delayed release used newer pointer")
            for end in [0.0,100.0] {
                let s = releasing(100*dir,end*dir)
                let late = location((100-end)*dir)
                s.mouseReleased(screen:late,window:late,eventX:late.x,timestamp:0.999,now:1.015)
                check(s.label == (end == 0 ? "取消" : "完成") && s.detail.contains("采用首次松开"),
                      "pointer motion after button-up changed the result")
                s.mouseReleased(screen:late,window:late,eventX:late.x,timestamp:1.02,now:1.03)
                check(s.record.count == 1, "duplicate up ended twice")
            }
        }
        let up = Session()
        up.vertical = true
        up.useHeldFrame = true
        check(up.press(at:origin,span:100), "vertical press with comparison")
        up.samplePointer(at:location(0,30),buttonDown:true,active:true,now:1)
        up.mouseReleased(screen:origin,window:location(0,65),eventX:nil,timestamp:1.01,now:1.02)
        check(up.label == "完成" && up.detail.contains("终点 -65%"), "horizontal policy changed vertical swipe")
        print("PASS   横向松手与窗口位置不一致、末帧回拉、短滑、延迟、抬起后移动、前一帧对照与纵向隔离")
        check(pointer.press(at:origin,span:1000), "begin notification check")
        pointer.drag(to:location(15))
        var roots = 0, meters = 0
        let observeRoot = pointer.objectWillChange.sink { roots += 1 }
        let observeMeter = pointer.meter.objectWillChange.sink { meters += 1 }
        for dx in 16...255 { pointer.drag(to:location(Double(dx))) }
        observeRoot.cancel()
        observeMeter.cancel()
        check(roots == 0 && meters == 240, "full window refreshed or meter updates lost")
        pointer.lift(at:origin)
        print("PASS   触控板拖动、起步误差、松手补帧、归中、快滑、取消，240 次移动中主界面通知 \(roots)，滑块通知 \(meters)")
        session.move(-60,span:100)
        session.move(-15,span:100)
        session.release()
        check(!session.running && session.label == "取消", "drag simulation")
        session.play(.example(right:false,commit:true))
        session.stop()
        check(!session.running && session.label == "取消", "interrupt playback")
        let first = try Trace.parse(standard)
        session.play(first, imported:true)
        try await Task.sleep(nanoseconds:350_000_000)
        check(!session.running && session.label == "完成", "cancelled task raced new playback")
        for path in CommandLine.arguments.dropFirst() {
            let trace = try Trace.fromFile(URL(fileURLWithPath:path))
            session.play(trace,imported:true)
            try await Task.sleep(nanoseconds:UInt64(trace.duration+150)*1_000_000)
            check(!session.direct && !session.live && !session.running &&
                  session.label == trace.samples.last!.step.name, "fixture playback")
            let end = Int(trace.samples.last!.position*100)
            check(session.record.first?.contains("终点 \(end)%") == true, "fixture terminal position")
            print("PASS   \(URL(fileURLWithPath:path).lastPathComponent)   定时预演 · 终点 \(end)% · \(session.label)")
        }
        let report = session.reportText("")
        check(report.contains("预演 · 拖动 · 横向") && report.contains("预演 · 回放 · 横向")
              && report.hasSuffix("本次没有本机检查记录"), "separate gesture-only report")
        print("PASS   预演运行时，回拉、播放、主动取消、中断后重播、最终帧")
        // Run the actual async job/pipe code against harmless, deterministic binaries.
        let echo = URL(fileURLWithPath: "/bin/echo")
        let probe = Diagnostics(executable: echo, preflight: { true })
        func settled(_ task: Diagnostics) async throws {
            for _ in 0..<120 {
                if !task.running { return }
                try await Task.sleep(nanoseconds:25_000_000)
            }
            fatalError("diagnostic process did not finish")
        }
        var plan = CapturePlan(ids: [1,3], asleep: true, canExcludeSelf: true)
        check(plan.trials.map(\.id) == [1,1,3,3] && plan.trials.map(\.filter) == [.direct,.excludingSelf,.excludingSelf,.direct], "sleep comparison order")
        check(plan.frameWait == .seconds(5) && SleepCheck.watchdog >= SleepCheck.lockLimit + SleepCheck.waitLimit + SleepCheck.afterDark, "sleep time budget")
        plan.markSuccess(plan.trials[0])
        plan.markSuccess(plan.trials[0])
        plan.markSuccess(plan.trials[2])
        check(plan.successful.isEmpty && plan.count(.direct) == 1, "mixed or repeated results cannot pass")
        plan.markSuccess(plan.trials[1])
        check(plan.successful == [.excludingSelf], "only exclusion has both displays")
        plan.markSuccess(plan.trials[3])
        check(plan.successful == [.direct, .excludingSelf], "both filters passed")
        let plain = CapturePlan(ids: [1,3], asleep: false, canExcludeSelf: true)
        check(plain.trials.count == 2 && plain.frameWait == .milliseconds(1200), "normal lock should not compare filters")
        let missingApp = CapturePlan(ids: [1,3], asleep: true, canExcludeSelf: false)
        check(missingApp.filters == [.direct] && missingApp.successful.isEmpty, "missing self app")
        let many = CapturePlan(ids: [1,2,3,4], asleep: true, canExcludeSelf: true)
        check(many.frameWait == .milliseconds(2500), "multi-display deadline")
        print("PASS   两种过滤方式轮换次序、混合结果不误判、双屏五秒等待、普通锁屏及多屏预算")
        let field = ProbeAction.allCases.filter { $0.warning != nil }
        check(field == [.locked, .asleep, .masks, .audio], "every field check requires confirmation")
        for action in field {
            probe.start(action)
            check(probe.stage == .starting && probe.output.contains(action.title), "missing immediate feedback")
            probe.start(.status)
            check(probe.action == action, "duplicate start accepted")
            try await settled(probe)
            check(probe.stage == .completed && probe.output.hasPrefix("\(action.rawValue)\n") && !probe.output.contains("等待本机工具响应"), "incorrect subprocess route")
            check(probe.observation == nil, "observation leaked across checks")
            if action == .masks {
                check(probe.heading.contains("待现场确认"), "capture alone is insufficient")
                for choice in Diagnostics.flash {
                    probe.observation = choice
                    check(probe.heading.contains("未通过"), "a visible flash must fail")
                }
                probe.observation = "未看清"
                check(probe.heading.contains("待现场确认"), "uncertain observation must not pass")
            }
            if let first = probe.choices.first { probe.observation = first }
            if action == .masks { check(probe.heading.contains("解锁状态下通过"), "known coverage required") }
        }
        check(probe.summary.contains("熄屏后未亮起") && probe.summary.contains("两屏全程显示隐私页")
              && probe.summary.contains("短片播放时本机无声"),
              "field observations lost")
        var allowed = false, requested = 0
        let denied = Diagnostics(executable: echo, preflight: { allowed }, requestAccess: { requested += 1; return false })
        for action in [ProbeAction.masks, .locked, .asleep] {
            denied.start(action)
            check(denied.stage == .needsAccess && !denied.running && requested == 0, "no capture or automatic prompt")
        }
        denied.askForScreenAccess()
        denied.askForScreenAccess()
        denied.recheckScreenAccess()
        denied.start(.masks)
        denied.askForScreenAccess()
        check(requested == 1 && denied.stage == .needsAccess, "repeated permission request")
        allowed = true
        denied.recheckScreenAccess()
        check(denied.stage == .accessReady && !denied.running, "grant unexpectedly started capture")
        denied.start(.masks)
        try await settled(denied)
        check(denied.stage == .completed && denied.output.hasPrefix("masks"), "explicit retry after grant")
        allowed = false
        denied.start(.status)
        try await settled(denied)
        check(denied.stage == .completed && requested == 1, "status must remain read-only")
        print("PASS   未授权不启动、不重复请求、权限恢复后需要手动开始、状态查询不受阻")
        let missing = Diagnostics(executable: nil)
        missing.start(.masks)
        check(missing.stage == .failed && missing.output.contains("TouchProbes"), "missing tool silently ignored")
        let failure = Diagnostics(executable: URL(fileURLWithPath: "/usr/bin/false"))
        failure.start(.audio)
        try await settled(failure)
        check(failure.stage == .failed && failure.output.contains("退出码"), "no exit status")
        print("PASS   四个现场入口、即时反馈、重复启动、报告分组、找不到工具和失败退出")
        print("手势发送权限预检  \(CGPreflightPostEventAccess() ? "已获准" : "未获准")（仅测试进程）")
        print(Languages.report())
    }
}
