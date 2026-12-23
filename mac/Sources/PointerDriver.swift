import AppKit

struct PointerStep {
    enum Action { case click, move, down, drag, up, scroll, magnify }
    enum Phase: Int64 {
        // Quartz phases differ numerically from AppKit's NSEvent.Phase.
        case begin = 1, change = 2, end = 4, cancel = 8
        fileprivate var cocoa: NSEvent.Phase {
            switch self {
            case .begin: return .began
            case .change: return .changed
            case .end: return .ended
            case .cancel: return .cancelled
            }
        }
    }
    let action: Action
    let phase: Phase
    let point: CGPoint
    let dx: Double
    let dy: Double
}

@MainActor
final class PointerDriver {
    enum Failure: LocalizedError {
        case invalid, sequence, pointer, scroll, magnifyUnsupported, denied
        var errorDescription: String? {
            switch self {
            case .invalid: return "指针位置或手势增量无效。"
            case .sequence: return "操作阶段不匹配，请抬手后重试。"
            case .pointer: return "无法构造鼠标事件。"
            case .scroll: return "系统未识别精确滚动事件。"
            case .magnifyUnsupported: return "当前系统未识别应用捏合事件，已停止本次缩放。"
            case .denied: return "请先核对触界的手势控制权限。"
            }
        }
    }

    private struct Active {
        let action: PointerStep.Action
        let live: Bool
        var point: CGPoint
        var x = 0.0, y = 0.0
        var scrolling = false
        var scale = 1.0
    }

    private var active: Active?
    private let source = CGEventSource(stateID:.privateState)
    private let preview: (([CGEvent])->Void)?

    init(preview: (([CGEvent])->Void)? = nil) {
        self.preview = preview
        source?.localEventsSuppressionInterval = 0
    }

    func send(_ step: PointerStep,live: Bool) throws {
        // Build and validate a full step first. An unsupported magnify must
        // not even move the pointer. Preview never asks for control access.
        guard step.point.x.isFinite, step.point.y.isFinite, step.dx.isFinite, step.dy.isFinite,
              abs(step.point.x) <= 1_000_000, abs(step.point.y) <= 1_000_000 else { throw Failure.invalid }
        if let active, active.live != live { throw Failure.sequence }
        var next = active
        // The stream's final cleanup is best effort. A failed cancel (e.g.
        // revoked access) must not leave other future inputs blocked.
        if step.phase == .cancel {
            switch (active?.action,step.action) {
            case (.down,.up), (.scroll,.scroll), (.magnify,.magnify): active = nil
            default: break
            }
        }
        let events = try prepare(step,live:live,next:&next)
        if live {
            guard CGPreflightPostEventAccess() else {
                if next == nil { active = nil }
                throw Failure.denied
            }
            for event in events { event.post(tap:.cgSessionEventTap) }
        } else {
            preview?(events)
        }
        active = next
    }

    private func prepare(_ step: PointerStep,live: Bool,next: inout Active?) throws -> [CGEvent] {
        let p = step.point
        switch step.action {
        case .click, .move, .down:
            guard next == nil else { throw Failure.sequence }
            var events = [try mouse(.mouseMoved,p)]
            if step.action == .move { return events }
            events.append(try mouse(.leftMouseDown,p))
            if step.action == .click {
                events.append(try mouse(.leftMouseUp,p))
            } else {
                next = Active(action:.down,live:live,point:p)
            }
            return events
        case .drag, .up:
            guard let prior = next, prior.action == .down else { throw Failure.sequence }
            if step.action == .up {
                next = nil
                return [try mouse(.leftMouseUp,p)]
            }
            let event = try mouse(.leftMouseDragged,p)
            event.setIntegerValueField(.mouseEventDeltaX,value:Int64((p.x-prior.point.x).rounded()))
            event.setIntegerValueField(.mouseEventDeltaY,value:Int64((p.y-prior.point.y).rounded()))
            next?.point = p
            return [event]
        case .scroll, .magnify:
            break
        }

        // The first midpoint selects the app under the fingers. Keep both the
        // pointer and every event anchored there even if the fingers drift.
        var events = [CGEvent]()
        if step.phase == .begin {
            guard next == nil else { throw Failure.sequence }
            next = Active(action:step.action,live:live,point:p)
            events.append(try mouse(.mouseMoved,p))
        }
        guard var current = next, current.action == step.action else { throw Failure.sequence }
        let terminal = step.phase == .end || step.phase == .cancel
        guard !terminal || (step.dx == 0 && step.dy == 0) else { throw Failure.invalid }
        if step.action == .magnify {
            current.scale *= 1 + step.dx
            guard step.dy == 0, (-0.5...1.0).contains(step.dx),
                  (0.125-0.000001...8.000001).contains(current.scale) else { throw Failure.invalid }
            events.append(try magnify(current.point,step.phase,step.dx))
        } else if terminal {
            if current.scrolling { events.append(try scroll(current.point,step.phase,0,0)) }
        } else {
            // Quartz stores precise point deltas as integers. Carry the
            // fraction forward, and begin on the first actual displacement.
            current.x += step.dx
            current.y += step.dy
            guard let x = Int32(exactly:current.x.rounded(.toNearestOrEven)),
                  let y = Int32(exactly:current.y.rounded(.toNearestOrEven)) else { throw Failure.invalid }
            if x != 0 || y != 0 {
                events.append(try scroll(current.point,current.scrolling ? .change : .begin,x,y))
                current.x -= Double(x)
                current.y -= Double(y)
                current.scrolling = true
            }
        }
        next = terminal ? nil : current
        return events
    }

    private func mouse(_ type: CGEventType,_ point: CGPoint) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource:source,mouseType:type,mouseCursorPosition:point,
                                  mouseButton:.left) else { throw Failure.pointer }
        event.flags = []
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState,value:1) }
        guard event.type == type, event.location == point else { throw Failure.pointer }
        return event
    }

    private func scroll(_ point: CGPoint,_ phase: PointerStep.Phase,_ x: Int32,_ y: Int32) throws -> CGEvent {
        // Positive delta moves the document with the fingers (right / down).
        guard let event = CGEvent(scrollWheelEvent2Source:source,units:.pixel,wheelCount:2,
                                  wheel1:y,wheel2:x,wheel3:0) else { throw Failure.scroll }
        event.flags = []
        event.location = point
        event.setIntegerValueField(.scrollWheelEventIsContinuous,value:1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase,value:phase.rawValue)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase,value:0)
        guard let ns = NSEvent(cgEvent:event), ns.type == .scrollWheel, ns.phase == phase.cocoa,
              ns.hasPreciseScrollingDeltas, ns.scrollingDeltaX == Double(x),
              ns.scrollingDeltaY == Double(y), event.location == point else { throw Failure.scroll }
        return event
    }

    private func magnify(_ point: CGPoint,_ phase: PointerStep.Phase,_ delta: Double) throws -> CGEvent {
        // Private gesture fields. Require AppKit to decode the actual type,
        // phase and incremental magnification before posting anything.
        if #available(macOS 28, *) { throw Failure.magnifyUnsupported }
        guard let type = CGEventType(rawValue:29), let subtype = CGEventField(rawValue:110),
              let magnitude = CGEventField(rawValue:113), let stage = CGEventField(rawValue:132),
              let event = CGEvent(source:source) else { throw Failure.magnifyUnsupported }
        event.type = type
        event.flags = []
        event.location = point
        event.setIntegerValueField(subtype,value:8)
        event.setIntegerValueField(stage,value:phase.rawValue)
        event.setDoubleValueField(magnitude,value:delta)
        guard let ns = NSEvent(cgEvent:event), ns.type == .magnify, ns.phase == phase.cocoa,
              abs(ns.magnification-delta) < 0.000001, event.location == point else {
            throw Failure.magnifyUnsupported
        }
        return event
    }
}
