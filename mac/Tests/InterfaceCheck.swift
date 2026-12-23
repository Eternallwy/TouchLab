import AppKit
import SwiftUI

// Draw only a fresh in-memory view tree. Never capture a screen or touch an existing window.
@main struct InterfaceCheck {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let box = NSRect(x:0,y:0,width:984,height:704)
        let view = NSHostingView(rootView:LabView().frame(width:984,height:704).preferredColorScheme(.light))
        let frame = CommandLine.arguments.contains("--secondary") ? box.offsetBy(dx:-1120,dy:70) : box
        let window = NSWindow(contentRect:frame,styleMask:.borderless,backing:.buffered,defer:false)
        window.contentView = view
        view.frame = box
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until:Date().addingTimeInterval(0.3))
        guard let rep = view.bitmapImageRepForCachingDisplay(in:box) else { throw LabFailure("无法创建测试画布") }
        view.cacheDisplay(in:box,to:rep)
        let data = rep.representation(using:.png,properties:[:])!
        try data.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
        print("已在内存中绘制手势实验室界面    \(rep.pixelsWide)×\(rep.pixelsHigh)")
        if CommandLine.arguments.contains("--drag") {
            func findPad(_ root: NSView) -> DragInputView? {
                if let pad = root as? DragInputView { return pad }
                for child in root.subviews {
                    if let pad = findPad(child) { return pad }
                }
                return nil
            }
            guard let pad = findPad(view), let session = pad.run, !session.direct,
                  pad.bounds.width > 400, pad.bounds.height >= 200, !window.isVisible
            else { throw LabFailure("未找到离屏拖动面板") }
            let center = CGPoint(x:pad.bounds.midX,y:pad.bounds.midY)
            let down = pad.convert(center,to:nil)
            guard view.hitTest(view.convert(down,from:nil)) === pad else {
                throw LabFailure("拖动区域被其他视图挡住")
            }
            // Exercise only the local NSView methods, without posting to the event queue.
            func event(_ type: NSEvent.EventType, dx:CGFloat) -> NSEvent {
                NSEvent.mouseEvent(with:type,location:CGPoint(x:down.x+dx,y:down.y),
                    modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                    windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
            }
            let start = window.convertPoint(toScreen:down)
            var screen = start
            pad.screenPoint = { screen }
            for sign in [-1.0,1.0] {
                screen = start
                pad.mouseDown(with:event(.leftMouseDown,dx:0))
                pad.endSampling() // The test must never sample the user's mouse.
                guard session.trackingPointer else { throw LabFailure("起点未记录") }
                session.drag(to:CGPoint(x:start.x+sign*pad.span*0.45,y:start.y))
                guard abs(session.fraction - sign*0.45) < 0.0001 else { throw LabFailure("手动进度错误") }
                screen.x = start.x+sign*pad.span*0.53
                pad.mouseUp(with:event(.leftMouseUp,dx:sign*pad.span*0.53))
                guard session.label == "完成", session.fraction == 0, !session.running, !session.trackingPointer,
                      !session.direct, !window.isVisible else { throw LabFailure("拖动结束状态不符") }
                for retreat in [false,true] {
                    screen = start
                    pad.mouseDown(with:event(.leftMouseDown,dx:0))
                    pad.endSampling()
                    screen.x += sign*(pad.span+2)
                    session.samplePointer(at:screen,buttonDown:true,active:true,now:CACurrentMediaTime())
                    guard session.fraction == sign else { throw LabFailure("未到满程") }
                    // A translated window can report the origin at full travel or vice versa.
                    if retreat { screen = start }
                    pad.mouseUp(with:event(.leftMouseUp,dx:retreat ? sign*pad.span : 0))
                    guard session.label == (retreat ? "取消" : "完成"),
                          session.detail.contains("采用屏幕"), !session.running,
                          !session.trackingPointer, !session.direct, !window.isVisible
                    else { throw LabFailure("松手时窗口换算干扰屏幕坐标 " + session.detail) }
                    print("PASS   \(session.detail)")
                }
            }
            print("PASS   离屏面板命中、按下、双向移动、抬起越过阈值、归中，未投递系统输入")
        }
    }
}
