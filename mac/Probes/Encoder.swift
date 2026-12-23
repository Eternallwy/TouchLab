import VideoToolbox
import CoreMedia
import Foundation

private let width = 1280
private let height = 720
private let frameCount = 24
private let fps: CMTimeScale = 60

// Render a neutral YUV field with a moving bar. No screen or camera access.
private func syntheticFrame(_ frame: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let props = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
    try requireOK(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      props, &buffer), "创建合成帧")
    guard let buffer else { throw ProbeError("无法取得合成帧") }
    try requireOK(CVPixelBufferLockBaseAddress(buffer, []), "映射合成帧")
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
            throw ProbeError("无法写入合成帧")
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        memset(base, plane == 0 ? 42 : 128, stride * CVPixelBufferGetHeightOfPlane(buffer, plane))
        if plane == 0 {
            for row in 0..<height { memset(base + row * stride + ((frame * 48) % (width - 96)), 210, 96) }
        }
    }
    return buffer
}

private final class EncodedFrames {
    private let lock = NSLock()
    private var ms = [Double]()
    private var dropped = 0
    private var failure: OSStatus?

    func receive(_ code: OSStatus, _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?, codec: CMVideoCodecType, start: TimeInterval) {
        let elapsed = (ProcessInfo.processInfo.systemUptime - start)*1000
        lock.lock()
        defer { lock.unlock() }
        if code != noErr { failure = code }
        if flags.contains(.frameDropped) { dropped += 1 }
        guard code == noErr, !flags.contains(.frameDropped), let sample, sample.isValid,
              sample.dataReadiness == .ready, sample.totalSampleSize > 0,
              sample.formatDescription?.mediaSubType.rawValue == codec else { return }
        ms.append(elapsed)
    }

    func verify(expected: Int) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw ProbeError("编码回调错误（\(failure)）") }
        if ms.count != expected { throw ProbeError("仅 \(ms.count)/\(expected) 帧有效，明确丢弃 \(dropped) 帧") }
        let sorted = ms.sorted()
        return String(format:"编码回调中位数 %.1f ms，最慢 %.1f ms", (sorted[expected/2-1] + sorted[expected/2]) / 2, sorted.last!)
    }
}

private func encode(_ codec: CMVideoCodecType, lowLatency: Bool) throws -> String {
    var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    if lowLatency { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
    var session: VTCompressionSession?
    try requireOK(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
        codecType: codec, encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil,
        compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session), "创建硬件会话")
    guard let session else { throw ProbeError("没有编码会话") }
    defer { VTCompressionSessionInvalidate(session) }
    try requireOK(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue), "启用实时编码")
    try requireOK(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse), "关闭帧重排序")
    try requireOK(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value:fps)), "设置预期帧率")
    try requireOK(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                        value: NSNumber(value: 6_000_000)), "设置测试码率")
    if lowLatency {
        let speed = VTSessionSetProperty(session, key:kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value:kCFBooleanTrue)
        if speed != noErr { report("当前编码器不支持优先速度（\(speed)），继续验证低延迟码率控制。") }
    }
    try requireOK(VTCompressionSessionPrepareToEncodeFrames(session), "准备编码")
    let results = EncodedFrames()
    var next = ProcessInfo.processInfo.systemUptime
    for i in 0..<frameCount {
        try cancellation.check()
        let image = try syntheticFrame(i)
        // Match a real-time source. Burst submission makes the low latency
        // encoder drop frames by design. Do not catch up after a stalled timer.
        let wait = next - ProcessInfo.processInfo.systemUptime
        if wait > 0 { Thread.sleep(forTimeInterval:wait) }
        let start = ProcessInfo.processInfo.systemUptime
        next = start + 1.0 / Double(fps)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image,
            presentationTimeStamp: CMTime(value: Int64(i), timescale: fps),
            duration: CMTime(value: 1, timescale: fps), frameProperties: nil, infoFlagsOut: nil) {
            results.receive($0, $1, $2, codec: codec, start:start)
        }
        try requireOK(status, "提交合成帧")
    }
    try requireOK(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "取回编码结果")
    let timing = try results.verify(expected:frameCount)
    report("\(frameCount)/\(frameCount) 帧有效。\(timing)")
    var hardware: Unmanaged<CFTypeRef>?
    let code = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                     allocator: nil, valueOut: &hardware)
    if code == noErr, let hw = hardware?.takeRetainedValue() as? Bool {
        guard hw else { throw ProbeError("实际返回了软件编码器") }
        return "已读回硬件加速状态"
    }
    // Some low-latency encoders omit the session property. Only accept an exact
    // ID match in the system list explicitly marked as hardware accelerated.
    var identity: Unmanaged<CFTypeRef>?
    var list: CFArray?
    if VTSessionCopyProperty(session,key:kVTCompressionPropertyKey_EncoderID,allocator:nil,valueOut:&identity) == noErr,
       let id = identity?.takeRetainedValue() as? String,
       VTCopyVideoEncoderList(nil,&list) == noErr,
       let encoders = list as? [[String:Any]],
       encoders.contains(where: {
           $0[kVTVideoEncoderList_EncoderID as String] as? String == id &&
           $0[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool == true
       }) {
        return "已按系统编码器标识确认硬件加速"
    }
    throw ProbeError("帧有效，硬件状态未确认（\(code)）")
}

func inspectEncoders() throws {
    report("VideoToolbox  ·  1280×720 合成帧，按 60 fps 节奏提交，目标 6 Mbps  ·  硬件必需，实时编码，禁用帧重排序")
    var available = 0
    for (codec, name) in [(kCMVideoCodecType_H264, "H.264"), (kCMVideoCodecType_HEVC, "HEVC")] {
        for low in [false, true] {
            let title = "\(name)  \(low ? "低延迟码率控制" : "常规实时")"
            do {
                report("— \(title)")
                let evidence = try encode(codec, lowLatency: low)
                available += 1
                report("硬编通过，\(evidence)")
            } catch {
                report("\(title)  未通过，\(explain(error))")
            }
        }
    }
    report("回调耗时只计从提交到收到压缩帧，未测持续帧率、屏幕采集、网络或解码显示。")
    if available == 0 { throw ProbeError("本次未确认任何可用硬编模式") }
}
