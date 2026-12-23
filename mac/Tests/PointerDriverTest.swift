import AppKit

// Only the preview path is exercised. No event posting, permission request,
// window lookup, hardware inspection or screen capture is needed.
@main
struct PointerDriverTest {
    @MainActor static func main() throws {
        try PointerStreamTests.run()
        let origin = CGPoint(x:-1431.25,y:103.5)
        let second = CGPoint(x:-1400.25,y:100.5)
        var batch = [CGEvent]()
        let driver = PointerDriver(preview:{ batch = $0 })
        typealias Action = PointerStep.Action
        typealias Phase = PointerStep.Phase

        func send(_ action: Action,_ phase: Phase = .change,_ point: CGPoint = .zero,
                  _ x: Double = 0,_ y: Double = 0) throws {
            batch = []
            try driver.send(PointerStep(action:action,phase:phase,point:point,dx:x,dy:y),live:false)
            precondition(batch.allSatisfy { $0.flags.isEmpty })
        }
        func reject(_ action: Action,_ phase: Phase,_ x: Double = 0,_ y: Double = 0) throws {
            do {
                try send(action,phase,origin,x,y)
                fatalError("Invalid sequence or value accepted")
            } catch is PointerDriver.Failure {
                precondition(batch.isEmpty)
            }
        }

        try send(.move,.change,origin)
        precondition(batch.map(\.type) == [.mouseMoved] && batch[0].location == origin)
        try send(.click,.end,second)
        precondition(batch.map(\.type) == [.mouseMoved,.leftMouseDown,.leftMouseUp])
        precondition(batch.allSatisfy { $0.location == second })
        precondition(batch[1].getIntegerValueField(.mouseEventClickState) == 1)
        try reject(.drag,.change)
        try send(.down,.begin,origin)
        precondition(batch.map(\.type) == [.mouseMoved,.leftMouseDown])
        try reject(.click,.end)
        try send(.drag,.change,second)
        precondition(batch.map(\.type) == [.leftMouseDragged] && batch[0].location == second)
        precondition(batch[0].getIntegerValueField(.mouseEventDeltaX) == 31)
        precondition(batch[0].getIntegerValueField(.mouseEventDeltaY) == -3)
        try send(.up,.cancel,second)
        precondition(batch.map(\.type) == [.leftMouseUp])
        try reject(.up,.end)
        print("PASS   负坐标副屏、移动、点按、按下拖动与中断释放")

        try send(.scroll,.begin,origin)
        precondition(batch.map(\.type) == [.mouseMoved] && batch[0].location == origin)
        try send(.scroll,.change,second,0.25,-0.25)
        precondition(batch.isEmpty)
        try send(.scroll,.change,second,0.75,-1.75)
        let first = NSEvent(cgEvent:batch[0])!
        precondition(first.type == .scrollWheel && first.phase == .began && first.hasPreciseScrollingDeltas)
        precondition(batch[0].location == origin && first.scrollingDeltaX == 1 && first.scrollingDeltaY == -2)
        try reject(.scroll,.change,Double.greatestFiniteMagnitude,0)
        try send(.scroll,.change,second,-17,30)
        let changed = NSEvent(cgEvent:batch[0])!
        precondition(changed.phase == .changed && changed.scrollingDeltaX == -17 && changed.scrollingDeltaY == 30)
        try send(.scroll,.end,second)
        precondition(batch[0].location == origin && NSEvent(cgEvent:batch[0])?.phase == .ended)
        try send(.scroll,.begin,second)
        try send(.scroll,.cancel,second)
        precondition(batch.isEmpty)
        try send(.scroll,.begin,second)
        try send(.scroll,.change,second,0,13)
        try send(.scroll,.cancel,second)
        precondition(NSEvent(cgEvent:batch[0])?.phase == .cancelled)
        print("PASS   双指滚动定位、亚点累积、正负方向、阶段与取消")

        try reject(.magnify,.change,0.1)
        try reject(.magnify,.begin,.nan)
        if #available(macOS 28, *) {
            try reject(.magnify,.begin)
            print("SKIP   此系统的应用捏合尚未适配")
            return
        }
        try send(.magnify,.begin,origin)
        precondition(batch.count == 2 && batch[0].type == .mouseMoved && batch[0].location == origin)
        let begin = NSEvent(cgEvent:batch[1])!
        precondition(begin.type == .magnify && begin.phase == .began && begin.magnification == 0)
        try reject(.scroll,.change,1,0)
        try reject(.magnify,.change,1.1)
        try reject(.magnify,.change,-0.51)
        try reject(.magnify,.change,.infinity)
        for delta in [0.25,-0.2,1,1,1] {
            try send(.magnify,.change,second,delta)
            let ns = NSEvent(cgEvent:batch[0])!
            precondition(batch.count == 1 && batch[0].location == origin)
            precondition(ns.type == .magnify && ns.phase == .changed && abs(ns.magnification-delta) < 0.000001)
        }
        try reject(.magnify,.change,0.01)
        try send(.magnify,.end,second)
        precondition(batch[0].location == origin && NSEvent(cgEvent:batch[0])?.phase == .ended)
        try send(.magnify,.begin,second)
        for _ in 0..<3 { try send(.magnify,.change,origin,-0.5) }
        try reject(.magnify,.change,-0.1)
        try send(.magnify,.cancel,origin)
        precondition(batch[0].location == second && NSEvent(cgEvent:batch[0])?.phase == .cancelled)
        print("PASS   AppKit 捏合类型、起点、增量、倍数与四阶段，未向系统投递")
    }
}
