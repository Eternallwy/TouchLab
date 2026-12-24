import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

let labVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

// Only changed, authenticated positions reach this buffer. Keep the first
// update responsive and collapse sub-frame bursts to the newest real sample.
// Never extrapolate motion or delay any begin, end or cancellation.
struct TabletDisplayPacer {
    private var last = -Double.infinity
    private var pending: (value: Double, time: TimeInterval)?
    var waiting: Bool { pending != nil }

    mutating func immediate(_ value: Double, after submitted: Double, at now: TimeInterval) -> Bool {
        // A reversal may undo an entire buffered move. Session validates
        // this sample but posts no event, so keep the previous event time.
        if value == submitted {
            pending = nil
            return true
        }
        if now-last < 0.005 {
            pending = (value,now)
            return false
        }
        pending = nil
        last = now
        return true
    }

    mutating func tick(at now: TimeInterval) -> Double? {
        guard let pending else { return nil }
        self.pending = nil
        guard (0...0.020).contains(now-pending.time) else { return nil }
        last = now
        return pending.value
    }
}

// Only the drag surface observes individual frames. The sidebar and action buttons
// update on mode changes, not three times per pointer movement.
struct MotionReading {
    var fraction = 0.0
    var frames = 0
    var label = "等待拖动"
    var percent: Int { Int(fraction * 100) }
}

@MainActor
final class MotionMeter: ObservableObject {
    @Published var reading = MotionReading()
}

enum GestureFinish: String {
    case released = "正常松手"
    case recovered = "连续确认松手"
    case uncertain = "松手位置未确认"
    case missing = "未收到松手事件"
    case focus = "窗口失焦"
    case removed = "面板已移除"
    case nextPress = "再次按下"
    case timeLimit = "拖动超过 30 秒"
    case sleep = "显示器休眠"
    case inactive = "会话失活"
    case closing = "窗口关闭"
    case stopped = "手动停止"
    case playback = "回放结束"
    case tabletRelease = "平板松手"
    case tabletCancel = "平板取消"
    case tabletDisconnect = "联调中断"
    case tabletInvalid = "手势数据不一致"
}

@MainActor
final class Session: ObservableObject {
    // Report relative progress only. Format it after the terminal event, off the drag path.
    private struct ReleaseReadings {
        let held: Double?
        let peak: Double
        let screen, window: Double
        let event: Double?
        let delay: TimeInterval
        let source: String
        private func percent(_ value: Double?) -> String {
            guard let value, (value * 100).isFinite else { return "无" }
            return String(format:"%.1f%%",value * 100)
        }
        var summary: String {
            " · 按住 \(percent(held)) · 松手屏幕 \(percent(screen)) · 窗口换算 \(percent(window)) · 采用\(source)"
        }
        var extra: String {
            let ms = String(format:"%.1f",delay * 1000)
            return " · 按住峰值 \(percent(peak)) · 事件位置 \(percent(event)) · 松手事件延迟 \(ms) ms"
        }
    }
    private var releaseReadings: ReleaseReadings?
    @Published var direct = false
    @Published private(set) var needsGestureAccess = false
    private let preflightGesture: () -> Bool
    private let requestGesture: () -> Bool
    @Published var flipped = false
    @Published var useHeldFrame = false
    @Published var vertical = false {
        didSet {
            guard !running, oldValue != vertical else { return }
            pointer = nil
            meter.reading = MotionReading()
            live = false
            if !needsGestureAccess {
                detail = vertical ? "向上拖动查看调度中心，向下拖动查看当前应用的窗口。" : "在相邻桌面之间左右拖动，回到起点后松手可取消。"
            }
        }
    }
    private enum Source: String {
        case drag = "拖动", playback = "回放", tablet = "平板"
    }
    private var source = Source.drag
    @Published private(set) var running = false
    var playing: Bool { running && source == .playback }
    var tabletRunning: Bool { running && source == .tablet }
    var tabletVertical: Bool { source == .tablet && axis }
    private var tabletSign = 0.0
    private var swipeBounds: CGRect?
    private static let swipeChecks = DisplaySwipeChecks()
    static func canTargetSwipe(_ bounds: CGRect) -> Bool { swipeChecks.allows(bounds) }
    static func selectSwipeTarget(_ bounds: CGRect, approved: [CGDirectDisplayID],
                                  observe: @escaping (SwipeObservation) -> Void) {
        swipeChecks.select(bounds, approved:approved, observe:observe)
    }
    static func cancelSwipeCheck(reset: Bool = false) { swipeChecks.abort(reset:reset) }
    let meter = MotionMeter()
    var fraction: Double { meter.reading.fraction }
    var label: String { meter.reading.label }
    var frames: Int { meter.reading.frames }
    @Published var changes = 0
    @Published var imported: Trace?
    @Published var detail = "事件在本地构造并读回。开启实测才会操作系统桌面。"
    @Published var record: [String] = []
    @Published var verdict: String = "尚未判定"
    var live = false
    private var axis = false
    private var sign = 1.0
    private var started: TimeInterval = 0
    private var ended: TimeInterval = -100
    private var track = DragTrack()
    private var pointer: PointerStroke?
    private var missedRelease = false
    private var lastHeldAt: TimeInterval?
    private var pendingLift: (at: TimeInterval, location: CGPoint)?
    var trackingPointer: Bool { pointer != nil }
    var pointerTravel: Double { (pointer?.span ?? 0) * fraction }
    private var waitForRelease = false
    private var task: Task<Void,Never>?
    private var clock: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var lastEvent = 0.0
    private var slowestEvent: TimeInterval = 0

    init(preflightGesture: @escaping () -> Bool = { CGPreflightPostEventAccess() },
         requestGesture: @escaping () -> Bool = { CGRequestPostEventAccess() }) {
        self.preflightGesture = preflightGesture
        self.requestGesture = requestGesture
    }

    // Returning from Settings may refresh the hint, but must never start a live gesture.
    func recheckGestureAccess() {
        guard needsGestureAccess else { return }
        needsGestureAccess = !preflightGesture()
        detail = needsGestureAccess
            ? "仍在预演。请核对「\(Bundle.main.bundleURL.lastPathComponent)」的控制权限。若已授权仍无效，请退出并重新打开触界。"
            : "手势控制权限已确认。当前仍在预演，请点「开启实测」。"
    }

    func log(_ s: String) {
        record.insert(s, at: 0)
        if record.count > 28 { record.removeLast() }
    }
    func observeChange() {
        guard live, running || clock-ended < 1.8 else { return }
        changes += 1
        log("系统报告活跃空间发生变化 · 仍需核对实际桌面")
    }
    func toggle() {
        guard !running else { return }
        if direct {
            direct = false
            detail = "已停止向系统发送手势"
            return
        }
        if !preflightGesture() {
            if !needsGestureAccess {
                needsGestureAccess = true
                _ = requestGesture()
            }
            recheckGestureAccess()
            return
        }
        needsGestureAccess = false
        do {
            try DockBridge.event(.begin,0)
            direct = true
            detail = vertical ? "实测已开。上滑查看调度中心，下滑查看当前应用的窗口。按 Esc 取消。" :
                "实测已开。请准备相邻桌面。按 Esc 取消。"
        } catch { detail = error.localizedDescription }
    }
    private func start(_ axis: Bool, source: Source) -> Bool {
        guard !running else { return false }
        self.source = source
        live = direct
        sign = flipped ? -1 : 1
        self.axis = axis
        meter.reading = MotionReading()
        changes = 0
        verdict = "尚未判定"
        started = clock
        running = true
        lastEvent = 0
        slowestEvent = 0
        return send(.begin,0)
    }
    @discardableResult
    private func send(_ phase: Step, _ p: Double, finish: GestureFinish? = nil) -> Bool {
        guard running else { return false }
        guard let output = DockBridge.frame(phase, sign*p, vertical:axis, started:frames > 0) else {
            meter.reading = MotionReading(label:phase.terminal ? "取消" : "等待移动")
            if phase.terminal { clear() }
            return true
        }
        let beforeEvent = clock
        let target = swipeBounds.map { CGPoint(x:$0.midX,y:$0.midY) }
        do {
            try DockBridge.event(output.step,output.progress,vertical:axis,post:live,target:target)
        } catch {
            if frames > 0 && live {
                try? DockBridge.event(.cancel,lastEvent,vertical:axis,post:true,target:target)
            }
            if swipeBounds != nil { Self.cancelSwipeCheck(reset:true) }
            direct = false
            if error is GestureAccessError { needsGestureAccess = true }
            detail = error.localizedDescription
            meter.reading = MotionReading(frames:frames, label:"已停止")
            log(detail)
            clear()
            return false
        }
        slowestEvent = max(slowestEvent,clock - beforeEvent)
        lastEvent = output.progress
        meter.reading = MotionReading(fraction:phase.terminal ? 0 : p, frames:frames+1, label:output.step.name)
        if phase.terminal {
            if live, !axis, let swipeBounds { Self.swipeChecks.complete(swipeBounds) }
            let elapsed = Int((clock-started)*1000)
            let cost = String(format:"%.2f",slowestEvent*1000)
            let reason = (finish ?? .playback).rawValue
            let result = "\(live ? "实测" : "预演") · \(source.rawValue) · \(axis ? "纵向" : "横向")\(phase.name) · \(reason) · \(frames) 次事件 · 终点 \(Int(p*100))% · 动作 \(elapsed) ms · 单次事件处理最长 \(cost) ms"
            let outcome = "\(reason) · 终点 \(Int(p*100))% · \(phase.name)"
            let comparison = releaseReadings?.summary ?? ""
            detail = outcome + comparison + (live ? "。请核对实际桌面。" : "。仅预演，未发送给桌面。")
            log(result + comparison + (releaseReadings?.extra ?? ""))
            clear()
        }
        return true
    }
    private func clear() {
        ended = clock
        swipeBounds = nil
        running = false
        pointer = nil
        pendingLift = nil
        lastHeldAt = nil
        track.reset()
        task?.cancel()
        task = nil
    }
    // The receiver owns connectivity and packet ordering. One tablet gesture
    // uses one axis and direction, independently of local drag/replay settings.
    @discardableResult
    func tablet(_ step: Step, _ position: Double, vertical: Bool, target: CGRect? = nil) -> Bool {
        guard position.isFinite, abs(position) <= 1,
              step != .end || abs(position) >= 0.5 else {
            if tabletRunning { stop(.tabletInvalid) }
            return false
        }
        if step == .begin {
            guard !running, !trackingPointer else { return false }
            if let target {
                guard target.width > 1, target.height > 1, !target.isInfinite, !target.isNull,
                      !direct || Self.swipeChecks.begin(target,vertical:vertical) else { return false }
            }
            swipeBounds = target
            guard start(vertical,source:.tablet) else { return false }
            tabletSign = 0
        } else {
            guard tabletRunning else { return false }
            guard target == nil || target == swipeBounds,
                  axis == vertical, position*tabletSign >= 0 else {
                stop(.tabletInvalid)
                return false
            }
        }
        if tabletSign == 0 && position != 0 { tabletSign = position < 0 ? -1 : 1 }
        // Drop duplicate hold samples. A terminal packet may be the first
        // delivery of a fast flick or the very last movement of a retreat.
        if position != fraction && !send(.update,position) { return false }
        guard step.terminal else { return true }
        return send(step,position,finish:step == .end ? .tabletRelease : .tabletCancel)
    }

    func disconnectTablet() {
        if tabletRunning { stop(.tabletDisconnect) }
        Self.cancelSwipeCheck(reset:true)
        direct = false
        live = false
    }

    func tabletAccessLost() {
        disconnectTablet()
        needsGestureAccess = true
        detail = GestureAccessError().localizedDescription
    }

    // A Space transition may deactivate the app without changing the login
    // session. Check the console and the lock flag, not NSApp.isActive.
    static func tabletDesktopAvailable() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String:Any] else { return false }
        return session["kCGSSessionOnConsoleKey"] as? Bool == true
            && session["kCGSessionLoginDoneKey"] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    // Isolate progress, permission to control the desktop, and interpretations
    // of the last gesture across the local and network test pages.
    func resetSurface() {
        stop(.removed)
        direct = false
        live = false
        source = .drag
        meter.reading = MotionReading()
        if !needsGestureAccess {
            detail = "事件在本地构造并读回。开启实测才会操作系统桌面。"
        }
    }

    @discardableResult
    func press(at location: CGPoint, span: Double) -> Bool {
        guard !running, !playing, pointer == nil, span.isFinite, span > 0,
              location.x.isFinite, location.y.isFinite else { return false }
        waitForRelease = false
        missedRelease = false
        pendingLift = nil
        lastHeldAt = nil
        pointer = PointerStroke(anchor:location, span:span, vertical:vertical)
        return true
    }
    func drag(to location: CGPoint) {
        guard let pointer else { return }
        move(pointer.offset(at:location),span:pointer.span)
    }
    // Handle the case where a Space transition swallows the view's mouseUp. A real mouseUp
    // has priority. Missing callbacks alone are never evidence of a release.
    func samplePointer(at location: CGPoint, buttonDown: Bool, active: Bool, now: TimeInterval) {
        guard let pointer else { return }
        if buttonDown {
            guard pendingLift == nil else { stop(.nextPress); return }
            lastHeldAt = now
            drag(to:location)
            return
        }
        // Vertical gestures and presses that have not moved use normal mouseUp only.
        guard running, !pointer.vertical, let held = lastHeldAt else { return }
        guard active else { stop(.focus); return }
        guard clock - started <= 30 else { stop(.timeLimit); return }
        guard let lift = pendingLift else {
            pendingLift = (now, location)
            return
        }
        // Keep the first observed release position. Subsequent free pointer movement
        // must never turn a retreat into a commit. Let queued mouseUp events win.
        guard now - lift.at >= 0.025 else { return }
        let end = pointer.offset(at:lift.location) / pointer.span
        guard (0...0.12).contains(lift.at - held), now - lift.at <= 0.12,
              fraction.isFinite, end.isFinite, abs(fraction) >= 0.5, abs(end) >= 0.5,
              fraction.sign == end.sign else { stop(.uncertain); return }
        self.lift(at:lift.location, finish:.recovered)
    }
    // For horizontal motion stay in screen space through the release. If the display
    // link already saw the button come up, freeze that first sample so a queued
    // mouseUp cannot incorporate subsequent free pointer movement.
    func mouseReleased(screen: CGPoint, window: CGPoint, eventX: CGFloat?,
                       timestamp: TimeInterval, now: TimeInterval) {
        guard let pointer else { return }
        guard !pointer.vertical else { lift(at:window); return }
        var point = screen
        var source = "屏幕"
        let recent = 0.12
        let useHeld = useHeldFrame && running && lastHeldAt.map {
            (0...recent).contains(now - $0) && $0 <= timestamp
        } == true
        if useHeld {
            source = "前一帧"
        } else if running, let first = pendingLift, first.at >= timestamp,
                  (0...recent).contains(first.at - timestamp) {
            point = first.location
            source = "首次松开"
        } else if !running || now - timestamp > 0.05 {
            // A click/flick can arrive entirely between refreshes. For a delayed
            // event the current pointer may already belong to a different motion.
            guard let eventX, eventX.isFinite else { stop(.uncertain); return }
            point.x = eventX
            source = "事件"
        }
        func relative(_ x: CGFloat) -> Double { (x - pointer.anchor.x) / pointer.span }
        releaseReadings = ReleaseReadings(held:running ? fraction : nil, peak:track.peak,
            screen:relative(screen.x), window:relative(window.x), event:eventX.map(relative),
            delay:now-timestamp, source:source)
        defer { releaseReadings = nil }
        if useHeld {
            self.pointer = nil
            release()
        } else {
            lift(at:point)
        }
    }
    func lift(at location: CGPoint, finish: GestureFinish = .released) {
        guard let pointer else { return }
        guard pointer.offset(at:location).isFinite else { stop(.uncertain); return }
        // A short flick can end between display refreshes. Flush its final position.
        drag(to:location)
        self.pointer = nil
        release(finish)
    }
    func move(_ d: Double, span: Double) {
        if playing || tabletRunning || waitForRelease { return }
        guard let p = track.move(offset:d,span:span,vertical:vertical) else { return }
        if !running && !start(vertical,source:.drag) { return }
        if fraction != p { send(.update,p) }
    }
    func release(_ finish: GestureFinish = .released) {
        waitForRelease = false
        guard !playing, !tabletRunning, let step = track.release(interrupted:false) else { return }
        send(step,fraction,finish:finish)
    }
    func stop(_ reason: GestureFinish = .stopped) {
        pointer = nil
        pendingLift = nil
        lastHeldAt = nil
        if running {
            waitForRelease = source == .drag && NSEvent.pressedMouseButtons & 1 != 0
            send(.cancel, fraction,finish:reason)
        }
        else { track.reset() }
    }
    func checkTimeout(buttonDown: Bool = NSEvent.pressedMouseButtons & 1 != 0) {
        if !buttonDown { waitForRelease = false }
        guard !playing, !tabletRunning, running || trackingPointer else { return }
        if running && clock - started > 30 { stop(.timeLimit); return }
        // The hardware button can be up while mouseUp is still in the event queue.
        // Cancel only if a second poll confirms there was no delivery.
        if !buttonDown && missedRelease { stop(.missing) }
        missedRelease = !buttonDown
    }
    func play(_ path: Trace, imported: Bool = false) {
        guard !trackingPointer, start(imported ? false : vertical,source:.playback) else { return }
        task = Task { [weak self] in
            guard let self else { return }
            for point in path.samples.dropFirst() {
                let delay = Double(point.ms)/1000 - (self.clock-self.started)
                if delay > 0 { try? await Task.sleep(nanoseconds:UInt64(delay*1_000_000_000)) }
                guard !Task.isCancelled, self.running else { return }
                // Avoid bursts of stale intermediate points after the main thread stalls.
                if point.step == .update && self.clock-self.started-Double(point.ms)/1000 > 0.04 { continue }
                if point.step.terminal && self.fraction != point.position {
                    guard self.send(.update,point.position) else { return }
                }
                guard self.send(point.step,point.position) else { return }
            }
        }
    }
    func read() {
        guard !running else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.tabSeparatedText, .plainText, .data]
        p.allowsMultipleSelection = false
        p.message = "选择触界安卓端导出的横滑 TSV 轨迹。载入后需手动按回放。"
        guard p.runModal() == .OK, let file = p.url else { return }
        imported = nil
        do {
            let trace = try Trace.fromFile(file)
            imported = trace
            detail = "已载入 \(trace.samples.count) 个采样点，时长 \(trace.duration) ms。按「回放」开始。"
        } catch { detail = error.localizedDescription }
    }
    func reportText(_ extra: String) -> String {
        let local = extra.trimmingCharacters(in: .whitespacesAndNewlines)
        let header = ["触界  ·  Mac 一期验证  v\(labVersion)", ProcessInfo.processInfo.operatingSystemVersionString,
                      DockBridge.version, Languages.report(), "\n手势与输入记录（新到旧）"]
        let entries = record.isEmpty ? ["本次没有手势或输入操作记录"] : record
        let checks = ["\n本机检查（执行顺序）", local.isEmpty ? "本次没有本机检查记录" : local]
        return (header + entries + checks).joined(separator: "\n")
    }
    func save(_ extra:String) {
        let p = NSSavePanel()
        p.allowedContentTypes = [.plainText]
        p.nameFieldStringValue = "触界-Mac-验证-v\(labVersion).txt"
        guard p.runModal() == .OK, let url = p.url else { return }
        do { try reportText(extra).write(to:url,atomically:true,encoding:.utf8) }
        catch { detail = "导出失败，请检查保存位置" }
    }
}

enum SwipeObservation: Equatable {
    case started, unchanged, onTarget, offTarget
}

// Compare only our empty panels' Space membership. A cancelled swipe or a
// desktop boundary can leave every screen unchanged. Neither blocks a retry.
struct SwipeRoute {
    enum Handling { case denied, direct, observeSpaces }

    let target: CGDirectDisplayID
    let approved: Set<CGDirectDisplayID>
    private(set) var disabled = false

    init(target: CGDirectDisplayID, approved: [CGDirectDisplayID]) {
        self.target = target
        self.approved = Set(approved)
    }

    func handling(_ connected: [CGDirectDisplayID], separate: Bool, vertical: Bool) -> Handling {
        guard !disabled, approved.contains(target), Set(connected) == approved,
              connected.count == approved.count else { return .denied }
        if connected.count == 1 { return .direct }
        guard separate else { return .denied }
        // Mission Control and App Exposé are system views. Their animation
        // cannot tell us which display changed Spaces during a horizontal swipe.
        return vertical ? .direct : .observeSpaces
    }

    mutating func observe(_ changed: [CGDirectDisplayID]) -> SwipeObservation {
        if changed.contains(where: { $0 != target }) { disabled = true }
        if disabled { return .offTarget }
        return changed.isEmpty ? .unchanged : .onTarget
    }
}

// A selection binds the current grant to the physical layout. The first
// real horizontal gesture starts observation without a separate trial.
@MainActor
private final class DisplaySwipeChecks {
    private struct Screen: Equatable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let pixels: CGSize
        let angle: Double
        let frame: CGRect

        init?(_ screen: NSScreen) {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            id = number.uint32Value
            guard CGDisplayIsActive(id) != 0, CGDisplayIsInMirrorSet(id) == 0 else { return nil }
            bounds = CGDisplayBounds(id)
            frame = screen.frame
            angle = CGDisplayRotation(id)
            pixels = CGSize(width:CGDisplayPixelsWide(id),height:CGDisplayPixelsHigh(id))
        }
    }
    private var route: SwipeRoute?
    private var layout = [Screen]()
    private var blocked = Set<CGDirectDisplayID>()
    private var markers = [NSPanel]()
    private var observedTarget = false
    private var onObservation: ((SwipeObservation) -> Void)?
    private var deadline: Task<Void,Never>?
    private var changes: AnyCancellable?
    private var generation = 0

    private func displays() -> [Screen] {
        let screens = NSScreen.screens
        let valid = screens.compactMap(Screen.init).sorted { $0.id < $1.id }
        return valid.count == screens.count ? valid : []
    }

    func select(_ bounds: CGRect, approved: [CGDirectDisplayID],
                observe: @escaping (SwipeObservation) -> Void) {
        abort(reset:false)
        layout = displays()
        guard let screen = layout.first(where:{ $0.bounds == bounds }) else { return }
        route = SwipeRoute(target:screen.id,approved:approved)
        onObservation = observe
    }

    private func handling(_ bounds: CGRect, vertical: Bool) -> SwipeRoute.Handling {
        guard let route, !blocked.contains(route.target), displays() == layout,
              layout.contains(where:{ $0.id == route.target && $0.bounds == bounds }) else { return .denied }
        return route.handling(layout.map(\.id),separate:NSScreen.screensHaveSeparateSpaces,vertical:vertical)
    }

    func allows(_ bounds: CGRect) -> Bool {
        handling(bounds,vertical:false) != .denied
    }

    func begin(_ bounds: CGRect, vertical: Bool) -> Bool {
        switch handling(bounds,vertical:vertical) {
        case .denied: return false
        case .direct:
            // Finish a preceding horizontal observation before a vertical
            // gesture can move its markers. Keep a detected mismatch blocked.
            guard !markers.isEmpty else { return true }
            evaluate(final:true)
            return handling(bounds,vertical:vertical) == .direct
        case .observeSpaces: break
        }
        deadline?.cancel()
        deadline = nil
        if !markers.isEmpty {
            // Reuse the observation through rapid reversals. No input is
            // queued while waiting for Dock to finish an animation.
            evaluate(final:false)
            return !markers.isEmpty
        }
        markers = layout.map { screen in
            let point = CGRect(x:screen.frame.midX,y:screen.frame.midY,width:2,height:2)
            let panel = NSPanel(contentRect:point,styleMask:[.borderless,.nonactivatingPanel],
                                backing:.buffered,defer:false)
            panel.collectionBehavior = [.ignoresCycle,.transient]
            panel.isReleasedWhenClosed = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.hasShadow = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.orderFrontRegardless()
            return panel
        }
        guard markers.allSatisfy({ $0.isOnActiveSpace }) else {
            finish(.offTarget)
            return false
        }
        let revision = generation
        changes = NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on:RunLoop.main).sink { [weak self] _ in
                guard let self, self.generation == revision else { return }
                self.evaluate(final:false)
            }
        onObservation?(.started)
        return true
    }

    private func changedScreens() -> [CGDirectDisplayID] {
        zip(layout,markers).compactMap { $1.isOnActiveSpace ? nil : $0.id }
    }

    func complete(_ bounds: CGRect) {
        guard !markers.isEmpty, layout.contains(where: { $0.id == route?.target && $0.bounds == bounds }) else { return }
        deadline?.cancel()
        let revision = generation
        deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds:1_100_000_000)
            guard !Task.isCancelled, let self, self.generation == revision else { return }
            self.evaluate(final:true)
        }
    }

    private func evaluate(final: Bool) {
        guard !markers.isEmpty, route != nil else { return }
        guard displays() == layout else { finish(.offTarget); return }
        let changed = changedScreens()
        guard let result = route?.observe(changed) else { return }
        if result == .offTarget { finish(.offTarget); return }
        if result == .onTarget { observedTarget = true }
        if final { finish(observedTarget ? .onTarget : .unchanged) }
    }

    private func finish(_ result: SwipeObservation) {
        if result == .offTarget, let id = route?.target { blocked.insert(id) }
        clearMarkers()
        onObservation?(result)
    }

    private func clearMarkers() {
        generation &+= 1
        deadline?.cancel()
        deadline = nil
        changes = nil
        observedTarget = false
        markers.forEach { $0.orderOut(nil) }
        markers.removeAll()
    }

    func abort(reset: Bool) {
        clearMarkers()
        route = nil
        onObservation = nil
        layout = []
        if reset { blocked.removeAll() }
    }
}
