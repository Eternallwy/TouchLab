import Foundation
import CoreGraphics

enum Step: String {
    case begin, update, end, cancel
    var number: Int32 {
        switch self { case .begin: return 1; case .update: return 2; case .end: return 4; case .cancel: return 8 }
    }
    var name: String {
        switch self { case .begin: return "开始"; case .update: return "移动"; case .end: return "完成"; case .cancel: return "取消" }
    }
    var terminal: Bool { self == .end || self == .cancel }
}

struct Point {
    let ms: Int
    let step: Step
    let position: Double
}

struct LabFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Time and progress are absolute so a dropped update never changes the final target.
struct Trace {
    let samples: [Point]
    var duration: Int { samples.last?.ms ?? 0 }

    static func fromFile(_ url: URL) throws -> Trace {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 524289) ?? Data()
        guard data.count <= 524288, let string = String(data: data, encoding: .utf8) else {
            throw LabFailure("请选择 512 KiB 以内的 UTF-8 轨迹")
        }
        return try parse(string)
    }

    static func parse(_ string: String) throws -> Trace {
        var result = [Point]()
        var direction: Double = 0
        for line in string.split(whereSeparator: \.isNewline) {
            let cells = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cells.count == 3, result.count < 16384,
                  let t = Int(cells[0]), (0...30000).contains(t),
                  let phase = Step(rawValue: String(cells[1])),
                  let amount = Double(cells[2]), amount.isFinite, abs(amount) <= 1,
                  (result.last?.ms ?? -1) < t, result.last?.step.terminal != true,
                  result.isEmpty ? (phase == .begin && t == 0 && amount == 0) : phase != .begin,
                  phase != .end || abs(amount) >= 0.5, amount * direction >= 0
            else { throw LabFailure("第 \(result.count+1) 行的时间、进度或事件顺序无效") }
            if amount != 0 { direction = amount.sign == .minus ? -1 : 1 }
            result.append(Point(ms: t, step: phase, position: amount))
        }
        guard result.count >= 3, result.last?.step.terminal == true else { throw LabFailure("轨迹缺少移动或结束标记") }
        return Trace(samples: result)
    }

    static func example(right: Bool, commit: Bool) -> Trace {
        let sign = right ? 1.0 : -1.0
        var path = [Point(ms: 0, step: .begin, position: 0)]
        // A full swipe is continuous. Only the explicit half-way test should wait.
        if commit {
            for i in 1...36 {
                let t = Double(i) / 36
                path.append(Point(ms: i*300/36, step: .update, position: sign * (t*t*(3-2*t))))
            }
            path.append(Point(ms: 308, step: .end, position: sign))
            return Trace(samples: path)
        }
        // 0.6 s out, 1 s held, then back. A steady hold emits no deltas.
        for i in 1...36 {
            let amount = 0.25 * (1 - cos(.pi * Double(i)/36))
            path.append(Point(ms: i*600/36, step: .update, position: sign*amount))
        }
        for i in 0...36 {
            let amount = 0.25 * (1 - cos(.pi * Double(i)/36))
            path.append(Point(ms: 1600+i*600/36, step: .update,
                              position: sign*(0.5-amount)))
        }
        path.append(Point(ms: 2220, step: .cancel, position: 0))
        return Trace(samples: path)
    }
}

// Pin the coordinate system and length on press, before a Space or window can move.
struct PointerStroke {
    let anchor: CGPoint
    let span: Double
    let vertical: Bool
    func offset(at point: CGPoint) -> Double {
        vertical ? anchor.y - point.y : point.x - anchor.x
    }
}

// An initial few points of mouse wobble shouldn't lock a horizontal swipe the wrong way.
// Once travel is deliberate, crossing the anchor only retracts this one gesture.
struct DragTrack {
    private(set) var running = false
    private(set) var value = 0.0
    private(set) var peak = 0.0
    private var sign = 0.0
    mutating func reset() { self = DragTrack() }
    mutating func move(offset: Double, span: Double, vertical: Bool = false) -> Double? {
        guard offset.isFinite, span.isFinite, span > 0 else { return nil }
        if !running {
            guard abs(offset) >= 5 else { return nil }
            running = true
        }
        if sign == 0 && (vertical || abs(offset) >= min(14, span*0.12)) {
            sign = offset < 0 ? -1 : 1
        }
        value = sign == 0 ? max(-1, min(1, offset/span)) : sign * min(1, max(0, offset*sign/span))
        if abs(value) > abs(peak) { peak = value }
        return value
    }
    mutating func release(interrupted: Bool) -> Step? {
        guard running else { return nil }
        defer { reset() }
        return !interrupted && abs(value) >= 0.5 ? .end : .cancel
    }
}

struct GestureAccessError: LocalizedError {
    static func pane(for version: OperatingSystemVersion) -> String {
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            return "系统与App保护覆盖"
        }
        return version.majorVersion == 27 ? "设备控制与数据访问" : "辅助功能"
    }
    static var settingsPath: String {
        "隐私与安全 → " + pane(for: ProcessInfo.processInfo.operatingSystemVersion)
    }
    var errorDescription: String? {
        "未确认手势控制权限。请在「\(Self.settingsPath)」核对当前版本的触界。"
    }
}

enum DockBridge {
    static var version: String {
        switch tl_modern() {
        case 1: return "macOS 27 · HID"
        case 0: return "macOS 15–26 · CGEvent"
        default: return "系统版本待适配"
        }
    }

    // Input positions are absolute, with positive y pointing down. On macOS 27
    // a vertical swipe must carry the first movement in Began, positive for up.
    // Never invent motion or emit a terminal event before the first movement.
    static func frame(_ step: Step, _ position: Double, vertical: Bool, started: Bool,
                      modern: Bool = tl_modern() == 1) -> (step: Step, progress: Double)? {
        guard vertical && modern else { return (step, position) }
        if !started {
            guard step == .update, position != 0 else { return nil }
            return (.begin, -position)
        }
        return (step, -position)
    }

    static func event(_ step: Step, _ progress: Double, vertical: Bool = false, post: Bool = false,
                      target: CGPoint? = nil) throws {
        let code = target.map {
            tl_swipe_at(vertical ? 2 : 1, step.number, progress, 0, post ? 1 : 0, $0.x, $0.y)
        } ?? tl_swipe(vertical ? 2 : 1, step.number, progress, 0, post ? 1 : 0)
        if code == 9 { throw GestureAccessError() }
        if code != 0 {
            let reason = [1:"事件参数无效", 2:"系统未提供所需接口", 3:"无法构造事件", 4:"无法读回事件",
                          5:"轴向读回失败", 6:"手势类型读回失败", 7:"进度不一致", 8:"阶段不一致",
                          10:"该 macOS 版本尚未适配", 11:"无法锁定目标屏幕"]
            throw LabFailure(reason[Int(code)] ?? "手势接口错误 \(code)")
        }
    }

    // Always offline. Exercise a complete cycle, plus a reversal, without posting.
    static func check() throws -> Int {
        var n = 0
        for vertical in [false,true] {
            for right in [false,true] {
                for commit in [false,true] {
                    var started = false
                    for p in Trace.example(right: right, commit: commit).samples {
                        guard let output = frame(p.step, p.position, vertical: vertical, started: started) else { continue }
                        try event(output.step, output.progress, vertical: vertical)
                        started = true
                        n += 1
                    }
                }
            }
        }
        return n
    }
}
