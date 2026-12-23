import Foundation
import AppKit
import CoreVideo
import CoreGraphics
import ScreenCaptureKit

// Link the real checkers without the CLI and without touching display or audio devices.
struct TestCancellation {
    func check() throws { throw ProbeError("硬件探测不可用于自动测试") }
    func cancel() {}
}
let cancellation = TestCancellation()

private func synthetic(_ width: Int, _ height: Int, opaque: Bool = true,
                       gray: (Int, Int) -> UInt8) throws -> CVPixelBuffer {
    var image: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess,
          let image, CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
        throw ProbeError("无法创建合成帧")
    }
    defer { CVPixelBufferUnlockBaseAddress(image, []) }
    let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(image)
    for y in 0..<height {
        for x in 0..<width {
            let p = base + (y * stride + x * 4)
            let value = gray(x, y)
            p[0] = value
            p[1] = value
            p[2] = value
            p[3] = opaque ? 255 : 0
        }
    }
    return image
}

private func testPrivacyPage() throws {
    for (w, h, count) in [(480, 310, 485), (480, 270, 8), (3024, 1964, 0), (2560, 1440, 0)] {
        guard let page = PrivacyPage.image(width: w, height: h) else {
            throw ProbeError("无法绘制合成隐私页")
        }
        let reference = try PrivacyReference(image: page)
        precondition(reference.width == w && reference.height == h)
        let target = Expectation.privacy(reference)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let frame = buffer else { throw ProbeError("无法创建隐私页验证帧") }
        func draw(flipped: Bool = false) throws {
            guard CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess else { throw ProbeError("锁定失败") }
            defer { CVPixelBufferUnlockBaseAddress(frame, []) }
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(frame), width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(frame),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                throw ProbeError("无法创建合成隐私屏幕")
            }
            if flipped { ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1) }
            ctx.draw(page, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        func changePixel(_ b: UInt8, _ g: UInt8, _ r: UInt8, _ a: UInt8) {
            precondition(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(frame, []) }
            let p = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self)
            p[0] = b; p[1] = g; p[2] = r; p[3] = a
        }
        if count > 0 {
            let black = try synthetic(w, h) { _,_ in 0 }
            precondition(measure(black, target)?.valid == false, "black passed as privacy page")
            let stripes = try synthetic(w, h) { x,_ in (x / 60).isMultiple(of: 2) ? 224 : 51 }
            precondition(measure(stripes, target)?.valid == false, "stripes passed as privacy page")
            try draw(flipped: true)
            precondition(measure(frame, target)?.valid == false, "upside-down artwork passed")
        }
        try draw()
        let good = measure(frame, target)
        precondition(good?.valid == true && good?.hits == w * h)
        changePixel(255, 255, 255, 255)
        let bad = measure(frame, target)
        precondition(bad?.valid == false && bad?.hits == w * h - 1)
        precondition(bad?.differences?.color == 1 && bad?.differences?.edge == 1)
        if count == 0 { continue } // Only scan the two native frames twice.
        changePixel(0, 0, 0, 0)
        let transparent = measure(frame, target)
        precondition(transparent?.valid == false && transparent?.differences?.transparent == 1)
        precondition(transparent?.differences?.color == 0 && transparent?.differences?.edge == 1)
        // Reproduce the two reported counts using one transparent corner and
        // opaque interior changes. The actual mismatch types remain unknown.
        do {
            precondition(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(frame, []) }
            let base = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(frame)
            for i in 0..<(count - 1) {
                let p = base + (1 + i / 32) * stride + (1 + i % 32) * 4
                p[0] = 255; p[1] = 255; p[2] = 255; p[3] = 255
            }
        }
        let mixed = measure(frame, target)
        precondition(mixed?.hits == w * h - count && mixed?.valid == false)
        precondition(mixed?.differences?.color == count - 1 && mixed?.differences?.transparent == 1)
        precondition(mixed?.differences?.edge == 1 && mixed?.differences?.interior == count - 1)
        var series = FrameResults()
        series.append(good, target: target)
        _ = try series.checked(target)
        series.append(mixed, target: target)
        series.append(bad, target: target)
        series.append(good, target: target)
        do {
            _ = try series.checked(target)
            fatalError("a later page erased a mismatch")
        } catch let error as ProbeError {
            precondition(error.description.contains("首个异常帧匹配 \(w * h - count)/\(w * h)"))
            precondition(error.description.contains("透明 1，色差 \(count - 1)，外缘 1，内部 \(count - 1)"))
        }
        var unreadable = FrameResults()
        let wrongSize = try synthetic(w - 2, h) { _,_ in 0 }
        unreadable.append(measure(wrongSize, target), target: target)
        unreadable.append(good, target: target)
        do {
            _ = try unreadable.checked(target)
            fatalError("a later page erased an unreadable frame")
        } catch let error as ProbeError {
            precondition(error.description.contains("不可读 1 帧") && !error.description.contains("色差"))
        }
    }
    print("PASS   原图尺寸 3024×1964、2560×1440，隐私页 485/8 点差异、透明与色差、外缘与内部、单点异常与不可读后恢复")
}

private func testDisplayTargets() throws {
    final class Display {
        let id: CGDirectDisplayID
        init(_ id: CGDirectDisplayID) { self.id = id }
    }
    let a = Display(1), b = Display(3), freshA = Display(1), freshB = Display(3)
    func pick(_ id: CGDirectDisplayID, _ current: [Display], _ prepared: [Display]) throws
        -> (display: Display, reused: Bool) {
        try resolveTarget(id, current: current, prepared: prepared, idOf: { $0.id })
    }
    let saved = [b, a]
    for original in saved {
        let result = try pick(original.id, [], saved)
        precondition(result.reused && result.display === original)
    }
    let live = try pick(1, [freshA], saved)
    let missing = try pick(3, [freshA], saved)
    let reversed = try pick(3, [freshB, freshA], [a, b])
    precondition(!live.reused && live.display === freshA)
    precondition(missing.reused && missing.display === b)
    precondition(!reversed.reused && reversed.display === freshB)
    precondition((try? pick(1, [a, freshA], saved)) == nil)
    precondition((try? pick(3, [], [b, freshB])) == nil)
    precondition((try? pick(4, [freshA, freshB], saved)) == nil)
    precondition((try? pick(1, [], [])) == nil)
}

private func testScreenTelemetry(_ image: CVPixelBuffer) throws {
    let start = ContinuousClock.now
    var results = FrameResults()
    results.markStarting(at: start)
    results.noteActivity(true)
    results.noteActivity(false)
    results.noteActivity(true)
    let empty = results.telemetry()
    precondition(empty.contains("屏幕回调 0") && empty.contains("活跃/非活跃通知 2/1"))
    precondition(empty.contains("首回调 —") && (try? results.checked(.locked)) == nil)

    let complete = SCFrameStatus.complete.rawValue
    func receive(_ milliseconds: Int, _ code: Int?, _ frame: CVPixelBuffer?, valid: Bool = true) {
        results.recordScreen(at: start.advanced(by: .milliseconds(milliseconds)), valid: valid,
                             statusCode: code, image: frame, target: .locked)
    }
    receive(12, complete, image, valid: false)
    receive(13, nil, image)
    receive(14, 9999, image)
    receive(15, SCFrameStatus.started.rawValue, image)
    receive(16, complete, nil)
    let failed = results.telemetry()
    for label in ["无效样本", "缺少状态", "未知状态", "started", "complete 无图像"] {
        precondition(failed.contains("\(label) × 1"))
    }
    precondition(failed.contains("屏幕回调 5，完整帧 0") && failed.contains("首完整帧 —"))
    precondition((try? results.checked(.locked)) == nil)
    receive(1_234, complete, image)
    receive(1_567, complete, image)
    _ = try results.checked(.locked)
    let success = results.telemetry()
    precondition(success.contains("屏幕回调 7，完整帧 2"))
    precondition(success.contains("首回调 12 ms，首完整帧 1234 ms"))
    var mask = FrameResults()
    mask.recordScreen(at: start, valid: true, statusCode: complete, image: nil, target: .mask)
    mask.append(FrameEvidence(hits: FrameEvidence.count, black: FrameEvidence.count, valid: true), target: .mask)
    precondition((try? mask.checked(.mask)) == nil, "missing image in a mask check was overlooked")
}

@MainActor private func testMaskFlow() async throws {
    let pattern = Marker(displayIndex: 0)
    guard let page = PrivacyPage.image(width: 480, height: 310) else { throw ProbeError("合成图生成失败") }
    let cover = Expectation.privacy(try PrivacyReference(image: page))
    for (coverOK, excludedOK) in [(false,true), (false,false), (true,false), (true,true)] {
        var steps: [MaskComparison.Step] = []
        var lines: [String] = []
        let verdict = try await MaskComparison.run(name: "合成屏", cover: cover, marker: pattern,
            validate: {}, capture: { step, target in
                steps.append(step)
                let valid = step == .covered ? coverOK : (step == .markerOnly || excludedOK)
                var evidence = FrameResults()
                evidence.append(FrameEvidence(hits: valid ? 384 : 200, black: 0, valid: valid), target: target)
                return evidence
            }, log: { lines.append($0) })
        precondition(steps == (excludedOK ? [.covered,.excluded] : [.covered,.excluded,.markerOnly]))
        precondition(verdict.covered == coverOK && verdict.excluded == excludedOK)
        precondition(verdict.passed == (coverOK && excludedOK))
        precondition(lines.contains { $0.contains("整屏排除") })
    }
    // Interrupt after the first stream. No exclusion or diagnostic is then safe.
    var captured: [MaskComparison.Step] = []
    do {
        _ = try await MaskComparison.run(name: "合成屏", cover: cover, marker: pattern,
            validate: { if !captured.isEmpty { throw ProbeError("模拟锁屏或窗口变化") } },
            capture: { step, _ in captured.append(step); return FrameResults() }, log: { _ in })
        fatalError("interruption did not stop the trial")
    } catch let failure as ProbeError {
        precondition(failure.description == "模拟锁屏或窗口变化" && captured == [.covered])
    }
    print("PASS   遮罩与整屏排除四种组合、单窗口诊断不抵消失败、中断后不再继续")
}

@main struct ProbeTests {
    @MainActor static func main() async throws {
        let ids: [CGDirectDisplayID] = [1,3]
        let both = try SleepSnapshot(expected: ids, current: [3,1]) { _ in true }
        let one = try SleepSnapshot(expected: ids, current: ids) { $0 == 1 }
        let none = try SleepSnapshot(expected: ids, current: ids) { _ in false }
        precondition(both.allAsleep && one.awake == [3] && none.awake == [1,3])
        precondition((try? SleepSnapshot(expected: ids, current: [1]) { _ in true }) == nil)
        precondition((try? SleepSnapshot(expected: [], current: []) { _ in true }) == nil)
        precondition((try? SleepSnapshot(expected: ids, current: [1,4]) { _ in true }) == nil)
        precondition(SleepCheck.watchdog >= SleepCheck.lockLimit + SleepCheck.waitLimit + 15)
        func expect(_ gate: inout SleepWait, _ frame: SleepSnapshot, _ ms: Int,
                    _ expected: SleepWait.Decision) throws {
            let result = try gate.observe(frame, elapsed: .milliseconds(ms), locked: true)
            precondition(result == expected, "sleep wait mismatch at \(ms) ms")
        }
        // Relative to the logged lock at 13:45:12.115, the previous tool exited
        // at 30.258 s and the display sleep notification arrived at 30.409 s.
        var gate = SleepWait()
        try expect(&gate, none, 30_258, .wait)
        try expect(&gate, one, 30_409, .wait)
        try expect(&gate, both, 30_750, .wait)
        try expect(&gate, both, 31_500, .wait)
        try expect(&gate, both, 31_750, .ready)
        try expect(&gate, one, 32_000, .wait)
        try expect(&gate, both, 32_250, .wait)
        try expect(&gate, both, 32_750, .wait)
        try expect(&gate, both, 88_000, .wait)
        try expect(&gate, both, 89_000, .ready)
        try expect(&gate, one, 90_000, .timeout)
        try expect(&gate, both, 91_000, .timeout)
        precondition((try? gate.observe(both, elapsed:.seconds(10), locked:false)) == nil)
        print("PASS   30.258 秒退出边界、30.409 秒熄屏通知、双屏延迟、意外亮屏、轮询停顿、超时和解锁")
        var observed = SleepWait()
        try expect(&observed, none, 5_000, .wait)
        for ms in [5_270, 5_520, 5_780, 6_040] { try expect(&observed, both, ms, .wait) }
        try expect(&observed, both, 6_320, .ready)
        let center = NotificationCenter()
        let continuity = LockContinuity()
        let observer = continuity.watchWake(in: center)
        try continuity.check(locked: true)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        center.removeObserver(observer)
        precondition((try? continuity.check(locked: true)) == nil, "missed a short wake")
        let relock = LockContinuity()
        precondition((try? relock.check(locked: false)) == nil)
        precondition((try? relock.check(locked: true)) == nil, "relocking resumed a stopped probe")
        print("PASS   模拟显示器短暂唤醒、解锁后迅速重锁均使本轮检查失效")
        try testDisplayTargets()
        print("PASS   5.27 秒双屏熄灭、6.32 秒稳定，双屏缺失、部分缺失、乱序、重复及新编号")
        let inner = Expectation.marker(Marker(displayIndex: 0))
        let outer = Expectation.marker(Marker(displayIndex: 1))
        let black = try synthetic(480,310) { _,_ in 0 }
        let clear = try synthetic(480,270,opaque: false) { _,_ in 0 }
        let visible = try synthetic(480,270) { x,y in x < 12 && y < 12 ? 180 : 0 }
        let a = try synthetic(480,310) { x,_ in [0,3,6].contains(x/60) ? 224 : 51 }
        let b = try synthetic(480,270) { x,_ in [1,4,7].contains(x/60) ? 205 : 60 }
        let half = try synthetic(480,270) { x,_ in x < 240 ? 0 : ([4,7].contains(x/60) ? 224 : 51) }
        let tiny = try synthetic(4,4) { _,_ in 0 }
        try testPrivacyPage()
        try await testMaskFlow()
        try testScreenTelemetry(a)
        print("PASS   屏幕零回调、流通知、异常样本、缺失图像、首回调与首完整帧耗时")
        precondition(measure(black,.mask)?.valid == true && measure(black,.locked)?.valid == false)
        precondition(measure(black,outer)?.valid == false && measure(clear,.mask)?.valid == false)
        precondition(measure(visible,.mask)?.valid == false && measure(tiny,.mask) == nil)
        precondition(measure(a,inner)?.valid == true && measure(b,outer)?.valid == true)
        precondition(measure(a,outer)?.valid == false && measure(b,inner)?.valid == false)
        precondition(measure(half,outer)?.valid == false && measure(a,.locked)?.valid == true)
        var locked = FrameResults()
        locked.note(.blank)
        locked.note(.suspended)
        locked.note(.idle)
        do {
            _ = try locked.checked(.locked)
            fatalError("a status-only stream passed without a frame")
        } catch let error as ProbeError {
            for name in ["blank", "suspended", "idle"] { precondition(error.description.contains(name)) }
        }
        locked.append(measure(a,.locked), target: .locked)
        _ = try locked.checked(.locked)
        print("PASS   空白、挂起和空闲状态不视为完整帧，后续有效帧可通过")
        var frames = FrameResults()
        precondition((try? frames.checked(.mask)) == nil)
        frames.append(measure(black,.mask), target: .mask)
        _ = try frames.checked(.mask)
        frames.append(measure(visible,.mask), target: .mask)
        frames.append(measure(black,.mask), target: .mask)
        precondition((try? frames.checked(.mask)) == nil, "a later black frame erased a visible sample")
        var excluded = FrameResults()
        excluded.append(measure(black,outer), target: outer)
        do {
            _ = try excluded.checked(outer)
            fatalError("black frame passed after exclusion")
        } catch let error as ProbeError {
            precondition(error.description.contains("仍为黑色"))
        }
        print("PASS   两屏合成帧、错屏、局部条纹、透明、持续黑屏、单个亮点与后续黑帧")
        try testAudioProbe()
        print("PASS   静默启动配置与合成音频，无回调、无有效样本、静音、弱信号、有效信号")
    }
}
