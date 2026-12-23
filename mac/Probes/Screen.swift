import AppKit
import ScreenCaptureKit

// Eight neutral stripes identify each display independently of its color profile.
// Avoid both all-dark and all-bright patterns, as well as a solid black marker.
struct Marker {
    let bits: Int
    init(displayIndex: Int) { bits = (displayIndex * 73 + 72) % 254 + 1 }
    func bright(_ column: Int) -> Bool { bits & (1 << column) != 0 }
}

enum Expectation {
    case locked, mask, privacy(PrivacyReference), marker(Marker)

    var isCover: Bool {
        switch self {
        case .mask, .privacy: return true
        case .locked, .marker: return false
        }
    }
}

struct FrameEvidence {
    static let columns = 24, rows = 16
    static var count: Int { columns * rows }
    let hits: Int
    let black: Int
    let valid: Bool
    var inspected = FrameEvidence.count
    // The two independent partitions refer to the same mismatches.
    struct Differences {
        var transparent = 0, color = 0, edge = 0
        var total: Int { transparent + color }
        var interior: Int { total - edge }
    }
    var differences: Differences? = nil
    var detail: String {
        let match = "匹配 \(hits)/\(inspected)"
        if let d = differences {
            return "\(match)，透明 \(d.transparent)，色差 \(d.color)，外缘 \(d.edge)，内部 \(d.interior)"
        }
        return "\(match)，不透明近黑 \(black)/\(inspected)"
    }
}

// Only the locally drawn artwork is retained. Camera/desktop pixels are never copied.
// BGRA bitmap and captured buffers both store the visual top row first.
struct PrivacyReference {
    let width: Int
    let height: Int
    private let pixels: [UInt8]
    private let blackPerRow: [Int]

    init(image: CGImage) throws {
        let width = image.width, height = image.height
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard width > 0, height > 0, max(width, height) <= 3840,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw ProbeError("隐私页尺寸或色彩空间不支持比对")
        }
        // Convert channel order at 1:1. Do not independently resample fine text and edges.
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var black = [Int](repeating: 0, count: height)
        try bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress,
                  let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space, bitmapInfo: format) else {
                throw ProbeError("无法生成隐私页比对图")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            for y in 0..<height {
                let row = (base + y * width * 4).assumingMemoryBound(to: UInt8.self)
                var count = 0
                for x in 0..<width {
                    let p = row + x * 4
                    guard p[3] == 255 else { throw ProbeError("隐私页原图含透明区域") }
                    if max(p[0], p[1], p[2]) <= 20 { count += 1 }
                }
                black[y] = count
            }
        }
        self.width = width
        self.height = height
        self.pixels = bytes
        self.blackPerRow = black
    }

    // Allow small profile differences. Near text and curves, allow subpixel
    // resampling within one pixel of the corresponding place in the original.
    private func matches(_ pixel: UnsafePointer<UInt8>, x: Int, y: Int) -> Bool {
        let index = (y * width + x) * 4
        let tolerance = 16
        for channel in 0..<3 {
            let value = Int(pixel[channel])
            let expected = Int(pixels[index + channel])
            if abs(value - expected) <= tolerance { continue }
            var low = expected, high = expected
            for row in max(0, y - 1)...min(height - 1, y + 1) {
                for col in max(0, x - 1)...min(width - 1, x + 1) {
                    let nearby = Int(pixels[(row * width + col) * 4 + channel])
                    low = min(low, nearby)
                    high = max(high, nearby)
                }
            }
            if value < low - tolerance || value > high + tolerance { return false }
        }
        return true
    }

    func measure(_ base: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int) -> FrameEvidence? {
        guard self.width == width, self.height == height, rowBytes >= width * 4 else { return nil }
        var d = FrameEvidence.Differences()
        var black = 0
        pixels.withUnsafeBufferPointer { reference in
            let original = reference.baseAddress!
            for y in 0..<height {
                let row = (base + y * rowBytes).assumingMemoryBound(to: UInt8.self)
                let expected = original + y * width * 4
                // Fast path still checks every BGRA byte, excluding only row padding.
                if memcmp(row, expected, width * 4) == 0 {
                    black += blackPerRow[y]
                    continue
                }
                for x in 0..<width {
                    let pixel = row + x * 4
                    if pixel[3] != 255 {
                        d.transparent += 1
                    } else {
                        if max(pixel[0], pixel[1], pixel[2]) <= 20 { black += 1 }
                        if matches(pixel, x: x, y: y) { continue }
                        d.color += 1
                    }
                    if x == 0 || y == 0 || x == width - 1 || y == height - 1 { d.edge += 1 }
                }
            }
        }
        let count = width * height
        return FrameEvidence(hits: count - d.total, black: black, valid: d.total == 0 && black < count,
                             inspected: count, differences: d)
    }
}

// Count points only. Never retain frames or report sampled RGB values.
func measure(_ image: CVPixelBuffer, _ target: Expectation) -> FrameEvidence? {
    guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
          CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(image) else { return nil }
    let width = CVPixelBufferGetWidth(image)
    let height = CVPixelBufferGetHeight(image)
    let stride = CVPixelBufferGetBytesPerRow(image)
    if case .privacy(let reference) = target {
        return reference.measure(base, width: width, height: height, rowBytes: stride)
    }
    let cols = FrameEvidence.columns, rows = FrameEvidence.rows
    guard width >= cols, height >= rows else { return nil }
    var hits = 0, black = 0
    for y in 0..<rows {
        let row = base + ((2 * y + 1) * height / (2 * rows)) * stride
        for x in 0..<cols {
            let pixel = (row + ((2 * x + 1) * width / (2 * cols)) * 4).assumingMemoryBound(to: UInt8.self)
            guard pixel[3] >= 250 else { continue }
            let hi = max(pixel[0], pixel[1], pixel[2])
            let lo = min(pixel[0], pixel[1], pixel[2])
            if hi <= 20 { black += 1 }
            switch target {
            case .locked:
                if hi > 20 { hits += 1 }
            case .privacy: return nil // Handled at capture resolution above.
            case .mask:
                if hi <= 20 { hits += 1 }
            case .marker(let marker):
                let bright = marker.bright(x * 8 / cols)
                if bright ? lo >= 175 : (lo >= 24 && hi <= 90) { hits += 1 }
            }
        }
    }
    let valid: Bool
    switch target {
    case .locked: valid = hits >= 4
    case .privacy: return nil
    case .mask: valid = hits == FrameEvidence.count
    case .marker: valid = hits >= FrameEvidence.count - 6
    }
    return FrameEvidence(hits: hits, black: black, valid: valid)
}

struct FrameResults {
    private(set) var frames = 0
    private(set) var best: FrameEvidence?
    private var firstMismatch: FrameEvidence?
    private var unreadable = 0
    var maskMismatch: Bool { firstMismatch != nil || unreadable > 0 }
    private var callbacks = 0, active = 0, inactive = 0
    private var start: ContinuousClock.Instant?
    private var firstCallback: Duration?, firstComplete: Duration?
    private var otherStatuses: [String: Int] = [:]

    mutating func markStarting(at time: ContinuousClock.Instant = .now) {
        start = time
    }

    mutating func noteActivity(_ isActive: Bool) {
        if isActive { active += 1 } else { inactive += 1 }
    }

    // Count every screen callback, even if it cannot safely provide evidence.
    mutating func recordScreen(at time: ContinuousClock.Instant, valid: Bool, statusCode: Int?,
                               image: CVPixelBuffer?, target: Expectation, interrupted: Bool = false) {
        callbacks += 1
        if callbacks == 1 { firstCallback = start?.duration(to: time) }
        guard !interrupted else { otherStatuses["检查中断", default: 0] += 1; return }
        guard valid else { otherStatuses["无效样本", default: 0] += 1; return }
        guard let statusCode else { otherStatuses["缺少状态", default: 0] += 1; return }
        guard let status = SCFrameStatus(rawValue: statusCode) else {
            otherStatuses["未知状态", default: 0] += 1
            return
        }
        guard status == .complete else { note(status); return }
        guard let image else {
            otherStatuses["complete 无图像", default: 0] += 1
            if target.isCover { unreadable += 1 }
            return
        }
        if frames == 0 { firstComplete = start?.duration(to: time) }
        append(measure(image, target), target: target)
    }

    private var statusSummary: String {
        otherStatuses.sorted { $0.key < $1.key }.map { "\($0.key) × \($0.value)" }.joined(separator: "、")
    }

    func telemetry() -> String {
        func latency(_ time: Duration?) -> String {
            guard let c = time?.components else { return "—" }
            return "\(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000) ms"
        }
        let counts = "屏幕回调 \(callbacks)，完整帧 \(frames)，首回调 \(latency(firstCallback))，首完整帧 \(latency(firstComplete))，活跃/非活跃通知 \(active)/\(inactive)"
        return otherStatuses.isEmpty ? counts : counts + "，" + statusSummary
    }

    mutating func note(_ status: SCFrameStatus) {
        let label: String
        switch status {
        case .complete: return
        case .idle: label = "idle"
        case .blank: label = "blank"
        case .suspended: label = "suspended"
        case .started: label = "started"
        case .stopped: label = "stopped"
        @unknown default: label = "未知状态"
        }
        otherStatuses[label, default: 0] += 1
    }
    mutating func append(_ evidence: FrameEvidence?, target: Expectation) {
        frames += 1
        if target.isCover {
            guard let evidence else { unreadable += 1; return }
            if !evidence.valid, firstMismatch == nil { firstMismatch = evidence }
        }
        if let evidence, evidence.hits > (best?.hits ?? -1) { best = evidence }
    }
    func checked(_ target: Expectation) throws -> String {
        if maskMismatch {
            var reason = "遮罩检查失败"
            if case .privacy = target { reason = "隐私页检查失败" }
            if let firstMismatch { reason += "，首个异常帧\(firstMismatch.detail)" }
            if unreadable > 0 { reason += "，不可读 \(unreadable) 帧（无图像、格式或尺寸不符）" }
            throw ProbeError("\(reason)，完整帧 \(frames)")
        }
        guard frames > 0 else {
            let summary = otherStatuses.isEmpty ? "无屏幕回调" : statusSummary
            throw ProbeError("采集已启动，未收到完整帧（\(summary)）")
        }
        guard let best else { throw ProbeError("收到 \(frames) 个完整帧，无法读取 BGRA 抽样") }
        let detail = "完整帧 \(frames)，最佳帧\(best.detail)"
        guard best.valid else {
            if case .locked = target { throw ProbeError("抽样近黑、透明或非黑点不足，\(detail)") }
            if best.black == FrameEvidence.count { throw ProbeError("仍为黑色，\(detail)") }
            throw ProbeError("未匹配本屏条纹，\(detail)")
        }
        return detail
    }
}

// Frame callbacks, display wake notifications and the main loop can observe
// different instants. Never discard an interruption because a later poll looks OK.
final class LockContinuity: @unchecked Sendable {
    private let mutex = NSLock()
    private var interruption: Error?

    func interrupt(_ error: Error) {
        mutex.lock()
        defer { mutex.unlock() }
        if interruption == nil { interruption = error }
    }
    func check(locked: Bool) throws {
        if !locked { interrupt(ProbeError("锁定已解除或锁屏状态不可用，停止检查")) }
        mutex.lock()
        defer { mutex.unlock() }
        if let interruption { throw interruption }
    }
    func watchWake(in center: NotificationCenter) -> NSObjectProtocol {
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.interrupt(ProbeError("稳定熄屏后收到系统显示器唤醒通知，停止检查"))
        }
    }
}

private final class FrameCheck: NSObject, SCStreamOutput, SCStreamDelegate {
    private let target: Expectation
    private let lock = NSLock()
    private var results = FrameResults()
    private var stopped: Int?

    private let continuity: LockContinuity?
    init(_ target: Expectation, continuity: LockContinuity?) {
        self.target = target
        self.continuity = continuity
    }

    func markStarting() {
        lock.withLock { results.markStarting() }
    }

    func telemetry() -> String {
        lock.withLock { results.telemetry() }
    }

    func streamDidBecomeActive(_ stream: SCStream) {
        lock.withLock { results.noteActivity(true) }
    }

    func streamDidBecomeInactive(_ stream: SCStream) {
        lock.withLock { results.noteActivity(false) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        stopped = (error as NSError).code
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let received = ContinuousClock.now
        var interrupted = false
        do { try continuity?.check(locked: isLocked()) } catch { interrupted = true }
        let valid = !interrupted && sample.isValid
        var code: Int?
        if valid {
            let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]]
            code = info?.first?[.status] as? Int
        }
        let image = code == SCFrameStatus.complete.rawValue ? sample.imageBuffer : nil
        lock.withLock {
            results.recordScreen(at: received, valid: valid, statusCode: code, image: image,
                                 target: target, interrupted: interrupted)
        }
    }

    func result() throws -> FrameResults {
        lock.lock()
        defer { lock.unlock() }
        if let stopped { throw ProbeError("采集流终止（\(stopped)）") }
        return results
    }
}

@MainActor private func pause(_ milliseconds: UInt64) async throws {
    try cancellation.check()
    try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    try cancellation.check()
}

private func probeSize(_ display: SCDisplay) -> (width: Int, height: Int) {
    let scale = 480.0 / Double(max(1, display.width, display.height))
    return (max(2, Int(Double(display.width) * scale) & ~1), max(2, Int(Double(display.height) * scale) & ~1))
}

@MainActor private func captureFrames(_ display: SCDisplay, excluding windows: [SCWindow] = [],
                                    markerOnly: SCWindow? = nil, target: Expectation,
                                    excludingApp: SCRunningApplication? = nil,
                                    frameWait: Duration = .milliseconds(1200),
                                    continuity: LockContinuity? = nil,
                                    whileCapturing: () throws -> Void = {},
                                    beforeStart: () throws -> Void = {}) async throws -> FrameResults {
    let config = SCStreamConfiguration()
    if case .privacy(let page) = target {
        // Use the actual opaque artwork size. Only the diagnostic output changes.
        config.width = page.width
        config.height = page.height
        config.captureResolution = .best
        config.preservesAspectRatio = false
    } else {
        let size = probeSize(display)
        config.width = size.width
        config.height = size.height
    }
    config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.colorSpaceName = CGColorSpace.sRGB
    config.showsCursor = false
    config.capturesAudio = false
    config.captureMicrophone = false
    config.queueDepth = 3
    if case .locked = target, continuity == nil { throw ProbeError("缺少锁屏监测，未采集") }
    let output = FrameCheck(target, continuity: continuity)
    let filter: SCContentFilter
    if let markerOnly {
        filter = SCContentFilter(desktopIndependentWindow: markerOnly)
    } else if let excludingApp {
        filter = SCContentFilter(display: display, excludingApplications: [excludingApp], exceptingWindows: [])
    } else {
        filter = SCContentFilter(display: display, excludingWindows: windows)
    }
    let stream = SCStream(filter: filter, configuration: config, delegate: output)
    let frameQueue = DispatchQueue(label: "TouchProbes.frames")
    try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: frameQueue)
    defer { try? stream.removeStreamOutput(output, type: .screen) }
    func checkState() throws {
        try cancellation.check()
        if case .locked = target {
            try continuity?.check(locked: isLocked())
        } else if isLocked() {
            throw ProbeError("屏幕已锁定，停止遮罩测试")
        }
        try whileCapturing()
    }
    try checkState()
    try beforeStart()
    try checkState()
    output.markStarting()
    do {
        try await stream.startCapture()
    } catch {
        try? await stream.stopCapture()
        throw ProbeError("启动采集流失败，\(explain(error))")
    }
    let started = ContinuousClock.now
    var reported = false
    defer {
        if case .locked = target, !reported { report(output.telemetry()) }
    }
    if case .locked = target {
        report("采集流已启动，最多等待 \(frameWait.formatted(.units(allowed: [.seconds, .milliseconds])))")
    }
    do {
        while true {
            try checkState()
            let state = try output.result()
            let elapsed = started.duration(to: .now)
            if target.isCover {
                // A static screen may emit just one complete frame. Observe briefly
                // for any mismatch and never let a later good frame erase one.
                if state.maskMismatch || (elapsed >= .milliseconds(300) && state.best?.valid == true) { break }
            } else if state.best?.valid == true { break }
            if elapsed >= frameWait { break }
            try await pause(50)
        }
        try checkState()
    } catch {
        try? await stream.stopCapture()
        throw error
    }
    try await stream.stopCapture()
    // Include callbacks already queued when stop completed, including a late mismatch.
    frameQueue.sync {}
    try checkState()
    let final = try output.result()
    if case .locked = target { report(final.telemetry()); reported = true }
    return final
}

struct SleepSnapshot: Equatable {
    let displays: [CGDirectDisplayID]
    let awake: Set<CGDirectDisplayID>
    var allAsleep: Bool { awake.isEmpty }

    init(expected: [CGDirectDisplayID], current: [CGDirectDisplayID],
         asleep: (CGDirectDisplayID) -> Bool) throws {
        guard !expected.isEmpty, Set(current) == Set(expected) else {
            throw ProbeError("显示器连接已变化，无法确认全部熄屏")
        }
        displays = expected
        // Query every screen even if the first is still awake.
        awake = Set(expected.filter { !asleep($0) })
    }

    var summary: String {
        displays.map { "\(displayName($0)) \(awake.contains($0) ? "未确认熄屏" : "已熄屏")" }.joined(separator: "，")
    }
}

struct SleepWait {
    enum Decision { case wait, ready, timeout }
    private var darkSince: Duration?
    private var lastSample: Duration?
    mutating func observe(_ snapshot: SleepSnapshot, elapsed: Duration, locked: Bool) throws -> Decision {
        guard locked else { throw ProbeError("等待熄屏时已解锁，未采集") }
        if elapsed >= .seconds(SleepCheck.waitLimit) { return .timeout }
        // A short blackout, or a long pause in sampling, is not a stable sleep state.
        if let lastSample, elapsed - lastSample > .seconds(1) { darkSince = nil }
        lastSample = elapsed
        guard snapshot.allAsleep else { darkSince = nil; return .wait }
        let first = darkSince ?? elapsed
        darkSince = first
        return elapsed - first >= .seconds(1) ? .ready : .wait
    }
}

// Keep descriptors local to one probe. SCDisplay is not constructible from an ID.
// A failed enumeration (including a permission error) must never become an empty list.
@MainActor private func captureDisplays(_ stage: String) async throws -> (displays: [SCDisplay], host: SCRunningApplication?) {
    let content: SCShareableContent
    do {
        content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    } catch {
        throw ProbeError("\(stage)查询失败，\(explain(error))")
    }
    let names = content.displays.map { "#\($0.displayID)" }.joined(separator: "、")
    report("\(stage) · 系统列出的采集目标 \(names.isEmpty ? "无" : names)")
    // Compare only against our own visible host. Never substitute an unrelated app or window.
    let host = content.applications.first {
        $0.processID == getppid() && ["dev.leo.touchlab", "dev.leo.touchlab.sleepcheck"].contains($0.bundleIdentifier)
    }
    return (content.displays, host)
}

func resolveTarget<T>(_ id: CGDirectDisplayID, current: [T], prepared: [T],
                      idOf: (T) -> CGDirectDisplayID) throws -> (display: T, reused: Bool) {
    for (list, reused) in [(current, false), (prepared, true)] {
        let matches = list.filter { idOf($0) == id }
        guard matches.count <= 1 else { throw ProbeError("同一编号对应多个采集目标，未建流") }
        if let display = matches.first { return (display, reused) }
    }
    throw ProbeError("没有匹配此屏的采集目标，未建流")
}

// Never print or persist these values. Reject descriptor reuse across a detected swap.
private struct Monitor: Equatable {
    let unit, vendor, model, serial: UInt32
    init(_ id: CGDirectDisplayID) {
        unit = CGDisplayUnitNumber(id)
        vendor = CGDisplayVendorNumber(id)
        model = CGDisplayModelNumber(id)
        serial = CGDisplaySerialNumber(id)
    }
}

@MainActor func inspectLocked(waitForSleep: Bool) async throws {
    let waitForLock = waitForSleep ? SleepCheck.lockLimit : 30
    let initial = try onlineDisplays()
    var prepared = [SCDisplay]()
    var host: SCRunningApplication?
    var monitors = [CGDirectDisplayID: Monitor]()
    func checkMonitors() throws {
        guard monitors.allSatisfy({ Monitor($0.key) == $0.value }) else {
            throw ProbeError("无法确认显示器与准备时一致，停止熄屏检查")
        }
    }
    if waitForSleep {
        report("正在准备显示器，请稍等。此时不启动采集。")
        guard !isLocked() else { throw ProbeError("请从解锁状态开始熄屏检查") }
        for id in initial { monitors[id] = Monitor(id) }
        (prepared, host) = try await captureDisplays("锁屏前")
        if host == nil {
            #if SLEEP_LAB
            throw ProbeError("未找到触界测试窗口，无法对照。请保持窗口可见后重试，无需锁屏。")
            #else
            report("未找到触界自身，无法执行 B 组。本轮只验证 A 组整屏采集。")
            #endif
        } else {
            report("已准备 A 组整屏和 B 组排除触界自身，将在稳定熄屏后分别新建采集流。")
        }
        try cancellation.check()
        guard !isLocked(), Set(try onlineDisplays()) == Set(initial) else {
            throw ProbeError("准备时已锁屏或显示器连接有变化，未采集")
        }
        try checkMonitors()
        // If preflight already failed, don't ask the user to sit through a lock cycle.
        for id in initial {
            guard prepared.filter({ $0.displayID == id }).count == 1 else {
                throw ProbeError("准备时无法唯一匹配\(displayName(id))，无需锁屏。本次未采集")
            }
        }
        report(SleepCheck.instructions)
    } else {
        report("请现场在 30 秒内按 ⌃⌘Q 手动锁屏，约 15 秒后再解锁。不会自动锁屏或解锁。")
    }
    let start = ContinuousClock.now
    while !isLocked() {
        guard start.duration(to: .now) < .seconds(waitForLock) else {
            throw ProbeError("未确认锁屏状态，没有采集")
        }
        try await pause(150)
    }
    let lockedAt = ContinuousClock.now
    let continuity = LockContinuity()
    var wakeObserver: NSObjectProtocol?
    defer {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }
    func elapsedText(_ duration: Duration) -> String {
        let c = duration.components
        return String(format: "%.2f 秒", Double(c.seconds) + Double(c.attoseconds) / 1e18)
    }
    func sampleDisplays() throws -> SleepSnapshot {
        try SleepSnapshot(expected: initial, current: onlineDisplays()) { CGDisplayIsAsleep($0) != 0 }
    }
    func requireDark(_ stage: String, log: Bool = true) throws {
        try cancellation.check()
        try continuity.check(locked: isLocked())
        let sample = try sampleDisplays()
        if log || !sample.allAsleep {
            report("锁屏后 \(elapsedText(lockedAt.duration(to: .now))) · \(stage) · \(sample.summary)")
        }
        guard sample.allAsleep else { throw ProbeError("\(stage)未确认全部熄屏，停止后续采集") }
        try checkMonitors()
    }

    if waitForSleep {
        report("已锁屏，最多等待 \(SleepCheck.waitLimit) 秒。全部屏幕连续报告熄灭 1 秒后才尝试采集。")
        var gate = SleepWait()
        var previous: SleepSnapshot?
        var nextReport = Duration.zero
        while true {
            let sample = try sampleDisplays()
            let elapsed = lockedAt.duration(to: .now)
            let decision = try gate.observe(sample, elapsed: elapsed, locked: isLocked())
            if previous != sample || elapsed >= nextReport {
                report("锁屏后 \(elapsedText(elapsed)) · \(sample.summary)")
                previous = sample
                nextReport = elapsed + .seconds(15)
            }
            if decision == .timeout {
                throw ProbeError("锁屏后 \(SleepCheck.waitLimit) 秒内未稳定熄屏，跳过本次采集。最后状态 · \(sample.summary)")
            }
            if decision == .ready { break }
            try await pause(250)
        }
        wakeObserver = continuity.watchWake(in: NSWorkspace.shared.notificationCenter)
        try requireDark("枚举采集目标前")
    } else {
        try await pause(2000)
        guard isLocked() else { throw ProbeError("锁定未持续 2 秒，没有采集") }
    }
    let ids = waitForSleep ? initial : try onlineDisplays()
    let current = try await captureDisplays(waitForSleep ? "熄屏后" : "锁屏后").displays
    if waitForSleep { try requireDark("枚举采集目标后") }
    var plan = CapturePlan(ids: ids, asleep: waitForSleep, canExcludeSelf: host != nil)
    var reused = Set<CGDirectDisplayID>()
    for trial in plan.trials {
        let id = trial.id
        try cancellation.check()
        try continuity.check(locked: isLocked())
        let name = waitForSleep ? "\(displayName(id)) · \(trial.filter.rawValue)" : displayName(id)
        func monitorSleep(_ stage: String, log: Bool) throws {
            guard waitForSleep else { return }
            do { try requireDark("\(name) \(stage)", log: log) }
            catch { continuity.interrupt(error); throw error }
        }
        var detail: String?
        do {
            let selection = try resolveTarget(id, current: current, prepared: prepared, idOf: { $0.displayID })
            if selection.reused { reused.insert(id) }
            let source = selection.reused ? "复用锁屏前同编号显示器描述" : "本次查询返回的显示器"
            report("\(name)  \(source)，准备新建采集流")
            detail = try await captureFrames(selection.display, target: .locked,
                                           excludingApp: trial.filter == .excludingSelf ? host : nil,
                                           frameWait: plan.frameWait, continuity: continuity, whileCapturing: {
                try monitorSleep("采集期间", log: false)
            }, beforeStart: {
                if waitForSleep {
                    try monitorSleep("启动前", log: true)
                } else {
                    report("\(name)  启动采集前 \(CGDisplayIsAsleep(id) != 0 ? "已熄屏" : "未确认熄屏")")
                }
            }).checked(.locked)
        } catch {
            try continuity.check(locked: isLocked())
            report("\(name)  未通过，\(explain(error))")
        }
        try cancellation.check()
        try continuity.check(locked: isLocked())
        if waitForSleep { try requireDark("\(name) 检查后") }
        if let detail {
            plan.markSuccess(trial)
            report("\(name)  \(waitForSleep ? "熄屏" : "锁屏")后新建流，抽样非全黑，\(detail)")
        }
    }
    if !reused.isEmpty {
        report("\(reused.count) 块屏使用了锁屏前的描述。即使取得有效帧，也未验证主机程序在熄屏后才启动的情况。")
    }
    report("锁屏试验结束。无法确认画面内容、屏幕是否全程熄灭或能否远程解锁。")
    report(plan.summary)
    guard !plan.successful.isEmpty else {
        throw ProbeError(waitForSleep ? "没有同一种方式在全部显示器上取得有效帧" : "部分显示器未确认有效帧")
    }
}

#if !SLEEP_LAB
// A reference-image mismatch is evidence, not a reason to skip testing the filter.
// Loss of permission, changed windows, cancellation or a lock aborts the trial.
struct MaskComparison {
    enum Step { case covered, excluded, markerOnly }
    let covered: Bool
    let excluded: Bool
    var passed: Bool { covered && excluded }

    @MainActor static func run(name: String, cover: Expectation, marker: Marker,
                               validate: () throws -> Void,
                               capture: (Step, Expectation) async throws -> FrameResults,
                               log: (String) -> Void = report) async throws -> Self {
        func check(_ step: Step, _ target: Expectation, _ label: String) async throws -> Bool {
            try validate()
            let frames = try await capture(step, target)
            try validate()
            do {
                let detail = try frames.checked(target)
                log("\(name)  \(label)通过，\(detail)")
                return true
            } catch {
                log("\(name)  \(label)未通过，\(explain(error))")
                return false
            }
        }
        let covered = try await check(.covered, cover, "隐私页比对")
        let excluded = try await check(.excluded, .marker(marker), "排除隐私页后的整屏条纹比对")
        log("\(name)  隐私页 \(covered ? "通过" : "未通过") · 整屏排除 \(excluded ? "通过" : "未通过")")
        if !excluded {
            _ = try await check(.markerOnly, .marker(marker), "仅标记窗口诊断（不计入通过）")
        }
        return Self(covered: covered, excluded: excluded)
    }
}

private final class MaskWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancellation.cancel() }
    }
}

private final class Stripes: NSView {
    var pattern = Marker(displayIndex: 0)
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        for index in 0..<8 {
            let gray: CGFloat = pattern.bright(index) ? 0.88 : 0.20
            NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1).setFill()
            let x = CGFloat(index) * bounds.width / 8
            NSRect(x: x, y: 0, width: bounds.width / 8 + 1, height: bounds.height).fill()
        }
    }
}

private final class PrivacyView: NSView {
    let page: CGImage
    init(screen: NSScreen) throws {
        let size = screen.frame.size
        let scale = min(screen.backingScaleFactor, 3840.0 / max(1, size.width, size.height))
        guard let page = PrivacyPage.image(width: Int((size.width * scale).rounded()),
                                           height: Int((size.height * scale).rounded())) else {
            throw ProbeError("隐私页绘制失败，未开始检查")
        }
        self.page = page
        super.init(frame: NSRect(origin: .zero, size: size))
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        NSGraphicsContext.current?.cgContext.draw(page, in: bounds)
    }
}

@MainActor private func panel(_ screen: NSScreen, content: NSView) -> NSWindow {
    let window = MaskWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - (content is PrivacyView ? 0 : 1))
    window.isOpaque = true
    window.hasShadow = false
    window.isReleasedWhenClosed = false
    window.animationBehavior = .none
    window.backgroundColor = .black
    window.contentView = content
    window.setFrame(screen.frame, display: true)
    return window
}

@MainActor func inspectMasks() async throws {
    let screens = NSScreen.screens
    let ids = try onlineDisplays()
    guard !isLocked(), screens.count >= 2, screens.count == ids.count,
          ids.allSatisfy({ CGDisplayIsActive($0) != 0 && CGDisplayIsInMirrorSet($0) == 0 }) else {
        throw ProbeError("请使用至少两块活动的扩展屏，保持解锁，不使用镜像模式")
    }
    report("即将在全部显示器上显示隐私页，请观察两屏有无闪现。按 Esc 提前结束，最长 12 秒。")
    try await pause(750)
    var panels: [(id: CGDirectDisplayID, mask: NSWindow, marker: NSWindow, pattern: Marker, page: CGImage)] = []
    defer {
        for p in panels { p.marker.orderOut(nil) }
        for p in panels { p.mask.orderOut(nil) }
        report("已撤下测试窗口，请核对本机显示。")
    }
    for (index, screen) in screens.enumerated() {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              ids.contains(id) else { throw ProbeError("无法匹配屏幕编号") }
        let pattern = Marker(displayIndex: index)
        let view = try PrivacyView(screen: screen)
        let stripes = Stripes(frame: NSRect(origin: .zero, size: screen.frame.size))
        stripes.pattern = pattern
        panels.append((id, panel(screen, content: view), panel(screen, content: stripes), pattern, view.page))
    }
    try cancellation.check()
    guard !isLocked(), Set(try onlineDisplays()) == Set(ids) else {
        throw ProbeError("屏幕已锁定或显示器连接变化，未显示测试窗口")
    }
    NSApp.activate()
    for p in panels {
        p.mask.orderFrontRegardless()
        p.mask.display()
    }
    panels.first?.mask.makeKey()
    for p in panels {
        p.marker.orderFrontRegardless()
        p.marker.display()
    }
    let shown = ContinuousClock.now
    try await pause(400)
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    var failures = 0
    var coveredCount = 0
    var excludedCount = 0
    func requirePanels() throws {
        try cancellation.check()
        guard !isLocked(), Set(try onlineDisplays()) == Set(ids) else {
            throw ProbeError("屏幕已锁定或显示器连接变化，停止对照")
        }
        for p in panels {
            guard p.mask.isVisible, p.marker.isVisible, p.mask.level > p.marker.level,
                  p.mask.frame == p.marker.frame, let screen = p.mask.screen, p.mask.frame == screen.frame,
                  screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == p.id,
                  CGDisplayIsActive(p.id) != 0, CGDisplayIsInMirrorSet(p.id) == 0 else {
                throw ProbeError("测试窗口或显示器状态变化，停止对照")
            }
        }
    }
    for p in panels {
        try requirePanels()
        var interrupted: Error?
        func checkWindows() throws {
            do { try requirePanels() }
            catch { interrupted = error; throw error }
        }
        do {
            guard let display = content.displays.first(where: { $0.displayID == p.id }) else {
                throw ProbeError("无法找到对应采集屏幕")
            }
            let name = displayName(p.id)
            guard let mask = content.windows.first(where: { $0.windowID == CGWindowID(p.mask.windowNumber) }),
                  let marker = content.windows.first(where: { $0.windowID == CGWindowID(p.marker.windowNumber) }) else {
                throw ProbeError("未找到本屏的遮罩或标记窗口")
            }
            guard mask.frame.equalTo(display.frame), marker.frame.equalTo(display.frame) else {
                throw ProbeError("窗口位置与目标屏不一致，遮罩\(mask.frame.equalTo(display.frame) ? "正确" : "偏移")，标记\(marker.frame.equalTo(display.frame) ? "正确" : "偏移")")
            }
            let reference = try PrivacyReference(image: p.page)
            report("\(name)  窗口位置匹配，按隐私页原图 \(reference.width)×\(reference.height) 核对")
            let result = try await MaskComparison.run(name: name, cover: .privacy(reference), marker: p.pattern,
                validate: {
                    try checkWindows()
                    guard CGPreflightScreenCaptureAccess() else {
                        let denied = ProbeError("录屏权限不可用，停止对照")
                        interrupted = denied
                        throw denied
                    }
                }, capture: { step, target in
                    try await captureFrames(display, excluding: step == .excluded ? [mask] : [],
                                            markerOnly: step == .markerOnly ? marker : nil, target: target,
                                            whileCapturing: checkWindows)
                })
            if result.covered { coveredCount += 1 }
            if result.excluded { excludedCount += 1 }
            if !result.passed { failures += 1 }
        } catch {
            if let interrupted { throw interrupted }
            try requirePanels()
            failures += 1
            report("\(displayName(p.id))  未通过，\(explain(error))")
        }
    }
    while shown.duration(to: .now) < .seconds(3) {
        try requirePanels()
        try await pause(100)
    }
    try requirePanels()
    report("通过数量 · 隐私页 \(coveredCount)/\(panels.count) 屏 · 排除后的整屏条纹 \(excludedCount)/\(panels.count) 屏")
    if failures > 0 { throw ProbeError("\(failures) 块屏幕未通过隐私页与条纹对照") }
    report("采集对照完成。请现场确认两屏只显示隐私页且没有闪现。未测锁屏、系统弹窗和解锁过程。")
}
#endif
