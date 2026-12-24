import Foundation
import CoreGraphics

// Coordinates are normalized to the visible image, not the panel or the H.264
// buffer. CGDisplayBounds already uses global desktop points (including origins
// left of or above the primary screen). Its upper endpoints are exclusive.
extension PointerPayload {
    func point(in bounds: CGRect, current: Bool = false) -> CGPoint {
        let end = current && (action == .drag || action == .move)
        func map(_ value: Int32, _ size: CGFloat) -> CGFloat {
            min(size-1, CGFloat(value) * size / 100_000)
        }
        return CGPoint(x:bounds.minX + map(end ? u : x,bounds.width),
                       y:bounds.minY + map(end ? v : y,bounds.height))
    }
}

// Serial, main-actor owner of the held button and of native gesture phases.
// A packet cannot choose whether to inject: the local mode must already match.
// Cancellation uses the mode and the last *applied* position of the original
// press even if the display, mode or connection has just disappeared.
@MainActor
final class PointerStream {
    typealias Sink = (PointerStep,Bool) throws -> Void
    private let send: Sink
    // Trigger a focus probe only for an accepted live click, never its retries.
    var onTap: ((UInt32,UInt32,CGPoint) -> Void)?
    private struct Active {
        let id: UInt32, live: Bool, bounds: CGRect, began: TimeInterval
        var last: PointerPayload
        var updated: TimeInterval
    }
    private var active: Active?
    private var high: UInt32 = 0
    private var finished: UInt32 = 0
    var current: UInt32 { active?.id ?? 0 }
    var running: Bool { active != nil }
    var epoch: UInt32? { active?.last.epoch }

    init(send: @escaping Sink) { self.send = send }

    func reset() {
        cancel()
        high = 0
        finished = 0
    }

    func reject(_ id: UInt32) {
        if let a = active, a.id <= id { cancel() }
        high = max(high,id)
    }

    private func finish(_ phase: PointerStep.Phase) throws {
        guard let a = active else { return }
        let end: PointerStep.Action
        switch a.last.action {
        case .drag: end = .up
        case .scroll: end = .scroll
        case .pinch: end = .magnify
        case .tap, .move: active = nil; return
        }
        let point = a.last.point(in:a.bounds,current:true)
        try send(PointerStep(action:end,phase:phase,point:point,dx:0,dy:0),a.live)
        active = nil
    }

    func cancel() {
        defer { active = nil }
        try? finish(.cancel)
    }

    @discardableResult func expire(_ now: TimeInterval) -> Bool {
        guard let a = active,
              now-a.updated >= 0.35 || (a.last.action != .drag && now-a.began >= 30) else { return false }
        cancel()
        return true
    }

    func handle(_ p: LivePacket, bounds: CGRect?, live: Bool, at t: TimeInterval) throws -> LivePacket.Kind {
        expire(t)
        guard let sample = p.pointer, p.stroke > 0, sample.valid, p.live == live,
              let box = bounds, box.width >= 2, box.height >= 2,
              !box.isInfinite, !box.isNull else { reject(p.stroke); return .aborted }
        if p.stroke != current {
            if p.stroke == finished && p.stroke == high && p.kind != .pointerActive { return .finished }
            guard p.stroke > high else { return .aborted }
            cancel()
            high = p.stroke
            let start = sample.point(in:box)
            if sample.action == .tap {
                guard p.kind == .pointerEnd else { return .aborted }
                try send(PointerStep(action:.click,phase:.end,point:start,dx:0,dy:0),live)
                finished = p.stroke
                if live { onTap?(sample.epoch,p.stroke,start) }
                return .finished
            }
            guard p.kind == .pointerActive else { return .aborted }
            let opening: PointerStep.Action?
            var u: Int32 = 0, v: Int32 = 0
            switch sample.action {
            case .tap: return .aborted
            case .move: opening = nil; u = sample.x; v = sample.y
            case .drag: opening = .down; u = sample.x; v = sample.y
            case .scroll: opening = .scroll
            case .pinch: opening = .magnify; u = 100_000
            }
            if let opening {
                try send(PointerStep(action:opening,phase:.begin,point:start,dx:0,dy:0),live)
            }
            let initial = PointerPayload(action:sample.action,epoch:sample.epoch,x:sample.x,y:sample.y,u:u,v:v)
            active = Active(id:p.stroke,live:live,bounds:box,began:t,last:initial,updated:t)
        }
        guard let a = active, a.bounds == box, a.live == live, a.last.epoch == sample.epoch,
              a.last.action == sample.action, a.last.x == sample.x, a.last.y == sample.y else {
            cancel()
            return .aborted
        }
        do {
            if p.kind == .pointerCancel {
                try finish(.cancel)
                finished = p.stroke
                return .finished
            }
            if a.last != sample {
                try apply(sample,after:a)
                active?.last = sample
            }
            active?.updated = t
            if p.kind == .pointerEnd {
                try finish(.end)
                finished = p.stroke
                return .finished
            }
            return .echo
        } catch {
            cancel()
            throw error
        }
    }

    private func apply(_ sample: PointerPayload, after a: Active) throws {
        let point = sample.point(in:a.bounds,current:true)
        func change(_ action: PointerStep.Action,_ dx: Double = 0,_ dy: Double = 0) throws {
            try send(PointerStep(action:action,phase:.change,point:point,dx:dx,dy:dy),a.live)
        }
        switch sample.action {
        case .tap: break
        case .move: try change(.move)
        case .drag: try change(.drag)
        case .scroll:
            let dx = Double(sample.u - a.last.u) * a.bounds.width / 100_000
            let dy = Double(sample.v - a.last.v) * a.bounds.height / 100_000
            try change(.scroll,dx,dy)
        case .pinch:
            // Native magnification is incremental. Split a large jump after
            // loss into bounded factors that multiply back to the same scale.
            var factor = Double(sample.u)/Double(a.last.u)
            while factor > 2 { try change(.magnify,1); factor /= 2 }
            while factor < 0.5 { try change(.magnify,-0.5); factor *= 2 }
            try change(.magnify,factor-1)
        }
    }
}
