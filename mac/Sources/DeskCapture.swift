import Foundation
import ScreenCaptureKit
import CoreGraphics
import VideoToolbox

private struct DeskVideoError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func videoCheck(_ code: OSStatus, _ what: String) throws {
    if code != noErr { throw DeskVideoError("\(what)失败（\(code)）") }
}

// Convert the VideoToolbox AVCC length prefixes in place. Always send the
// parameter sets with each IDR so a newly selected display can start unaided.
enum DeskAnnexB {
    static func read(_ sample: CMSampleBuffer) throws -> (data: Data, idr: Bool) {
        guard sample.isValid, sample.dataReadiness == .ready,
              let format = sample.formatDescription, format.mediaSubType.rawValue == kCMVideoCodecType_H264,
              let block = sample.dataBuffer else { throw DeskVideoError("无效的 H.264 编码帧") }
        var size = 0, count = 0, prefix: Int32 = 0
        try videoCheck(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
            parameterSetIndex:0,parameterSetPointerOut:nil,parameterSetSizeOut:nil,
            parameterSetCountOut:&count,nalUnitHeaderLengthOut:&prefix),"读取 H.264 参数")
        guard prefix == 4, (2...16).contains(count) else { throw DeskVideoError("编码器返回了未知的 H.264 格式") }
        let n = CMBlockBufferGetDataLength(block)
        guard n >= 5, n < 16_777_216 else { throw DeskVideoError("编码帧大小异常") }
        var bytes = Data(count:n)
        var idr = false
        try bytes.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            try videoCheck(CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n,destination:p.baseAddress!),"复制视频帧")
            var i = 0
            while i < n {
                guard n-i >= 5 else { throw DeskVideoError("H.264 数据单元不完整") }
                let length = Int(UInt32(bigEndian:p.loadUnaligned(fromByteOffset:i,as:UInt32.self)))
                guard length > 0, length <= n-i-4 else { throw DeskVideoError("H.264 数据单元长度无效") }
                if p[i+4] & 31 == 5 { idr = true }
                p[i] = 0; p[i+1] = 0; p[i+2] = 0; p[i+3] = 1
                i += 4 + length
            }
        }
        guard idr else { return (bytes,false) }
        var packet = Data()
        packet.reserveCapacity(n+256)
        for i in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            try videoCheck(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                parameterSetIndex:i,parameterSetPointerOut:&pointer,parameterSetSizeOut:&size,
                parameterSetCountOut:nil,nalUnitHeaderLengthOut:nil),"读取 H.264 参数集")
            guard let pointer, size > 0, size < 65536 else { throw DeskVideoError("H.264 参数集无效") }
            packet.append(contentsOf:[0,0,0,1])
            packet.append(pointer,count:size)
        }
        packet.append(bytes)
        return (packet,true)
    }
}

// Use an absolute deadline for moving content. A late callback should not
// shift every subsequent deadline, nor should it earn a burst of old frames.
struct DeskCadence {
    static let fps: Int32 = 120
    static let tick = 1.0 / Double(fps)
    let rate: Int32
    // Periodic full-screen refreshes can fill the relay with a single
    // large IDR. Loss, display changes and explicit refresh still force it.
    let keyInterval: Int
    private var next: TimeInterval?

    init(lightweight: Bool = false, hz: Int? = nil) {
        if let hz, hz > 0 { rate = Int32(min(hz,Int(Self.fps))) }
        else { rate = Self.fps }
        keyInterval = (lightweight ? 60 : 10) * Int(rate)
    }

    func wait(at now: TimeInterval) -> TimeInterval {
        guard let next, next-now > 0.0002 else { return 0 }
        return next-now
    }

    mutating func submitted(at now: TimeInterval) {
        let deadline = next ?? now
        // At most 3 ms of phase correction. Restart immediately after idle.
        let interval = 1.0 / Double(rate)
        let base = now-deadline >= interval ? now : max(deadline,now-0.003)
        next = base + interval
    }
}

// Snapshot from the UI without synchronously dispatching to the capture queue.
// Only aggregate counters leave this object. No surface or per-frame timestamp.
final class CaptureCounts {
    private let lock = NSLock()
    private var images = 0, attempts = 0, dropped = 0, peakMS = 0
    func image() { lock.withLock { images += 1 } }
    func attempt() { lock.withLock { attempts += 1 } }
    func callback(after elapsed:TimeInterval, dropped:Bool) {
        lock.withLock {
            if dropped { self.dropped += 1 }
            peakMS = max(peakMS,Int(elapsed*1000))
        }
    }
    func sample() -> (images:Int,attempts:Int,dropped:Int,peakMS:Int) {
        lock.withLock {
            defer { images = 0; attempts = 0; dropped = 0; peakMS = 0 }
            return (images,attempts,dropped,peakMS)
        }
    }
}

// Soft IDR budget only. VideoToolbox may overshoot, especially for text.
// Preserve the complete access unit and adjust the next refresh instead.
struct RelayKeyBudget {
    private var previous: (size: Int, rate: Int)?
    private var ramp: (rate: Int, left: Int)?

    static func payload(rate: Int, fast: Bool) -> Int {
        // 120 ms on the wire. Reserve 25% for parity, tags and packet headers.
        let wire = min(fast ? 120_000 : 40_000,max(24_000,rate*120/8000))
        return wire*3/4
    }

    func request(rate: Int, fast: Bool, pixels: Int) -> Int {
        let bytes = Self.payload(rate:rate,fast:fast)
        let floor = max(400_000,rate/4)
        if let previous {
            // Avoid chasing a simple scene or carrying a strong reduction
            // from a previous screenful of text into a small refresh.
            if previous.size <= bytes*3/4 { return rate }
            let estimate = previous.rate*bytes/previous.size
            return min(rate,max(floor,estimate))
        }
        // No IDR size history yet. On a large canvas start with a generous
        // 250 ms estimate and tune it after the first actual access unit.
        guard pixels > bytes*16 else { return rate }
        return min(rate,max(floor,bytes*32))
    }

    mutating func record(size: Int, rate: Int, target: Int, fast: Bool) {
        guard size > 0 else { return }
        previous = (size,rate)
        // An immediate jump back to the full rate can put all the saved
        // bytes into the first prediction. Only ramp after an oversized IDR.
        ramp = size > Self.payload(rate:target,fast:fast) && rate < target ? (rate,7) : nil
    }

    mutating func interRate(target: Int) -> Int {
        guard let step = ramp, step.left > 0, step.rate < target else {
            ramp = nil
            return target
        }
        ramp = (step.rate + step.rate/4,step.left-1)
        return step.rate
    }
}

// Confined to the capture queue. Never wait for a codec callback on the UI
// or gesture queue. Only one picture is in VT and the newest surface survives
// while it is busy. No encoded P picture is skipped on the encoder side.
final class DeskH264 {
    typealias Output = (Data,Bool,Int,Int) -> Void
    typealias Limit = () -> (wait: TimeInterval, bitrate: Int, fast: Bool)
    private let queue: DispatchQueue
    private let width, height: Int
    private let output: Output
    private let failure: (String) -> Void
    private var encoder: VTCompressionSession?
    private(set) var bitrate: Int
    private(set) var encoderRate: Int
    private var keyBudget: RelayKeyBudget?
    private var encodedFast = false
    private var limit: Limit?
    private var latest: CVPixelBuffer?
    private var dirty = false
    private var force = true
    private var pending = false
    // Count encoded pictures, not wall time. The first small change after
    // an idle desktop should not pay for a new full-screen IDR.
    private var picturesSinceIDR = 0
    private var lastAttempt: TimeInterval = -100
    private var submitTime: TimeInterval = -100
    private var lastPTS: Int64 = 0
    private var drops = 0
    private var retry: DispatchWorkItem?
    private var waitingForBudget = false
    private var cadence: DeskCadence
    private let bitrateRange: ClosedRange<Int>
    private let counts: CaptureCounts?
    private var clock: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(width: Int,height: Int,bitrate: Int,queue: DispatchQueue,lightweight: Bool = false,
         hz: Int? = nil, limit: Limit? = nil,
         counts: CaptureCounts? = nil,
         onFrame: @escaping Output,onError: @escaping (String)->Void) throws {
        self.counts = counts
        self.width = width
        self.height = height
        self.queue = queue
        output = onFrame
        failure = onError
        cadence = DeskCadence(lightweight:lightweight,hz:hz)
        bitrateRange = (lightweight ? 400_000 : 1_000_000)...64_000_000
        let target = min(bitrateRange.upperBound,max(bitrateRange.lowerBound,bitrate))
        self.bitrate = target
        encoderRate = target
        if lightweight && limit != nil { keyBudget = RelayKeyBudget() }
        self.limit = limit
        // Low-latency rate control dropped consecutive pictures at native
        // resolution and 120 Hz. Keep real-time hardware AVC without B frames.
        encoder = try makeSession(target)
    }

    private func makeSession(_ target: Int) throws -> VTCompressionSession {
        let spec: [CFString:Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:true]
        var enc: VTCompressionSession?
        try videoCheck(VTCompressionSessionCreate(allocator:nil,width:Int32(width),height:Int32(height),
            codecType:kCMVideoCodecType_H264,encoderSpecification:spec as CFDictionary,
            imageBufferAttributes:nil,compressedDataAllocator:nil,outputCallback:nil,refcon:nil,
            compressionSessionOut:&enc),"启动 H.264 硬件编码")
        guard let enc else { throw DeskVideoError("没有可用的硬件编码器") }
        do {
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_RealTime,value:kCFBooleanTrue),"启用实时编码")
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_AllowFrameReordering,value:kCFBooleanFalse),"禁用帧重排")
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_ExpectedFrameRate,value:cadence.rate as NSNumber),"设置视频帧率")
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaximumRealTimeFrameRate,value:cadence.rate as NSNumber)
            // Also keep the fallback encoder from choosing a short default GOP.
            // The explicit counter below works when the property is unsupported.
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaxKeyFrameInterval,value:cadence.keyInterval as NSNumber)
            try videoCheck(VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_AverageBitRate,value:target as NSNumber),"设置视频码率")
            // Match the SDR capture settings, including when the decoder has
            // only the Annex B stream and no Core Video attachments.
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_ColorPrimaries,value:kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_TransferFunction,value:kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_YCbCrMatrix,value:kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_MaxFrameDelayCount,value:0 as NSNumber)
            VTSessionSetProperty(enc,key:kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,value:kCFBooleanTrue)
            try videoCheck(VTCompressionSessionPrepareToEncodeFrames(enc),"准备视频编码")
            return enc
        } catch {
            VTCompressionSessionInvalidate(enc)
            throw error
        }
    }

    deinit { if let encoder { VTCompressionSessionInvalidate(encoder) } }

    func stop() {
        retry?.cancel()
        retry = nil
        limit = nil
        latest = nil
        guard let enc = encoder else { return }
        encoder = nil
        VTCompressionSessionInvalidate(enc)
    }

    func submit(_ buffer: CVPixelBuffer) {
        guard encoder != nil else { return }
        counts?.image()
        latest = buffer
        dirty = true
        pump()
    }

    func requestKeyframe() {
        force = true
        pump()
    }

    func checkTimeout() {
        if pending && clock-submitTime > 2 { fail("硬件编码超时，请重新开始回传。") }
    }

    private func fail(_ text: String) {
        guard encoder != nil else { return }
        stop()
        failure(text)
    }

    private func wake(after delay: TimeInterval, forBudget: Bool = false) {
        // A new frame can bypass a static IDR cooldown, but never a sender
        // budget. Replace the cooldown if the sender asks us to wait.
        if retry != nil && !forBudget { return }
        retry?.cancel()
        waitingForBudget = forBudget
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            self.waitingForBudget = false
            self.pump()
        }
        retry = work
        queue.asyncAfter(deadline:.now()+delay,execute:work)
    }

    private func pump() {
        guard let encoder, let image = latest, !pending, !waitingForBudget, dirty || force else { return }
        let t = clock
        // Avoid an IDR storm on packet loss. A static desktop may emit no
        // further callbacks, so retry on our own timer using the latest frame.
        let untilKey = 0.10 - (t-lastAttempt)
        if force && untilKey > 0 && !dirty {
            wake(after:untilKey)
            return
        }
        var fast = false
        if let budget = limit?() {
            if budget.wait > 0 {
                wake(after:min(0.25,max(0.001,budget.wait)),forBudget:true)
                return
            }
            bitrate = min(bitrateRange.upperBound,max(bitrateRange.lowerBound,budget.bitrate))
            fast = budget.fast
        }
        let remaining = cadence.wait(at:t)
        if remaining > 0 {
            // submit() continues to replace latest while this timer is armed.
            // If input stops, the final pending frame still gets its turn.
            wake(after:remaining,forBudget:true)
            return
        }
        cadence.submitted(at:t)
        let key = (force || picturesSinceIDR >= cadence.keyInterval) && untilKey <= 0
        if key { lastAttempt = t; force = false }
        // Only one frame is in VT. Restore the current target immediately
        // or after a short ramp. MinAllowedFrameQP stuck for an entire AVC
        // session on tested hardware even when subsequent changes succeeded.
        encodedFast = fast
        var target = (key ? keyBudget?.request(rate:bitrate,fast:fast,pixels:width*height)
                          : keyBudget?.interRate(target:bitrate)) ?? bitrate
        if target != encoderRate {
            var rc = VTSessionSetProperty(encoder,key:kVTCompressionPropertyKey_AverageBitRate,value:target as NSNumber)
            if rc != noErr && target != bitrate {
                keyBudget = nil
                target = bitrate
                rc = VTSessionSetProperty(encoder,key:kVTCompressionPropertyKey_AverageBitRate,value:target as NSNumber)
            }
            guard rc == noErr else { fail("调整视频码率失败（\(rc)）"); return }
            encoderRate = target
        }
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame:true] as CFDictionary : nil
        lastPTS = max(lastPTS+1,Int64(t*90_000))
        let stamp = CMTime(value:lastPTS,timescale:90_000)
        pending = true
        dirty = false
        submitTime = t
        counts?.attempt()
        let rc = VTCompressionSessionEncodeFrame(encoder,imageBuffer:image,
            presentationTimeStamp:stamp,duration:CMTime(value:1,timescale:cadence.rate),
            frameProperties:options,infoFlagsOut:nil) { [weak self] status,flags,sample in
            self?.queue.async { [weak self] in
                self?.receive(status,flags,sample,key)
            }
        }
        if rc != noErr { fail("提交视频帧失败（\(rc)）") }
    }

    private func receive(_ status: OSStatus,_ flags: VTEncodeInfoFlags,_ sample: CMSampleBuffer?,_ requested: Bool) {
        guard encoder != nil else { return }
        pending = false
        guard status == noErr else { fail("硬件编码失败（\(status)）"); return }
        counts?.callback(after:clock-submitTime,dropped:flags.contains(.frameDropped) || sample == nil)
        if flags.contains(.frameDropped) || sample == nil {
            drops += 1
            if drops >= 10 { fail("硬件编码连续丢帧，请重新开始回传。"); return }
            force = force || requested
            if dirty { pump() }
            else {
                queue.asyncAfter(deadline:.now()+0.02) { [weak self] in
                    guard let self, self.drops != 0 else { return }
                    self.dirty = true
                    self.pump()
                }
            }
            return
        }
        do {
            let unit = try DeskAnnexB.read(sample!)
            drops = 0
            if unit.idr {
                picturesSinceIDR = 1
                keyBudget?.record(size:unit.data.count,rate:encoderRate,target:bitrate,fast:encodedFast)
            }
            else {
                picturesSinceIDR += 1
                if requested { force = true }
            }
            output(unit.data,unit.idr,width,height)
            pump()
        } catch { fail(error.localizedDescription) }
    }
}

// One-shot stream. Only the lifecycle latch is shared between queues. stop()
// revokes output immediately, then tears down capture and VT off the UI thread.
final class DeskCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    typealias Viewport = (width: Int,height: Int,hz: Int)
    private let id: CGDirectDisplayID
    private let lightweight: Bool
    private let viewport: Viewport?
    private let bitrate: Int
    private let limit: DeskH264.Limit?
    let counts = CaptureCounts()
    private let frames: DeskH264.Output
    private let error: (String)->Void
    private let queue = DispatchQueue(label:"dev.leo.touchlab.capture",qos:.userInitiated)
    private let latch = NSLock()
    private var started = false, closed = false
    private var active: Bool { latch.withLock { started && !closed } }
    private var stream: SCStream?
    private var codec: DeskH264?
    private var watchdog: DispatchSourceTimer?
    private var produced = false

    init(id: CGDirectDisplayID, bitrate: Int = 4_000_000, lightweight: Bool = false, udp _: Bool = false,
         viewport: Viewport? = nil, limit: DeskH264.Limit? = nil,
         onFrame: @escaping (Data,Bool,Int,Int)->Void,onError: @escaping (String)->Void) {
        self.id = id
        self.lightweight = lightweight
        self.viewport = viewport
        self.bitrate = bitrate
        self.limit = limit
        frames = onFrame
        error = onError
    }

    static func dimensions(_ width: Int,_ height: Int,viewport: Viewport? = nil) -> (Int,Int) {
        let w = max(width,2), h = max(height,2)
        // Fit the current orientation without cropping or upscaling. The
        // wire allows 4096 per axis; the NV12 hardware path needs even sizes.
        let maxW = max(2,min(w,4096,viewport?.width ?? w)) & ~1
        let maxH = max(2,min(h,4096,viewport?.height ?? h)) & ~1
        let scale = min(Double(maxW)/Double(w), Double(maxH)/Double(h))
        return (min(maxW,max(2,Int((Double(w)*scale/2).rounded())*2)),
                min(maxH,max(2,Int((Double(h)*scale/2).rounded())*2)))
    }

    func start() {
        guard latch.withLock({ () -> Bool in
            guard !started && !closed else { return false }
            started = true
            return true
        }) else { return }
        queue.async { [weak self] in
            guard let self, self.active else { return }
            guard CGPreflightScreenCaptureAccess() else {
                self.fail("请先允许当前触界版本录屏。"); return
            }
            let firstFrameDeadline = ProcessInfo.processInfo.systemUptime + 8
            let timer = DispatchSource.makeTimerSource(queue:self.queue)
            timer.schedule(deadline:.now()+0.25,repeating:0.25)
            timer.setEventHandler { [weak self] in
                guard let self, self.active else { return }
                if !self.produced && ProcessInfo.processInfo.systemUptime > firstFrameDeadline {
                    self.fail("未收到首帧，请核对录屏授权和显示器。")
                } else { self.codec?.checkTimeout() }
            }
            self.watchdog = timer
            timer.resume()
            SCShareableContent.getExcludingDesktopWindows(true,onScreenWindowsOnly:true) { [weak self] content,err in
                self?.queue.async { [weak self] in
                    guard let self, self.active else { return }
                    guard let screen = content?.displays.first(where:{ $0.displayID == self.id }) else {
                        self.fail(err == nil ? "所选显示器已离线或不可采集。" : "无法读取显示器，请核对录屏授权。")
                        return
                    }
                    self.open(screen)
                }
            }
        }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.codec?.requestKeyframe()
        }
    }

    func stop() {
        guard retire() else { return }
        queue.async { self.dispose() }
    }

    private func retire() -> Bool {
        latch.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
    }

    private func fail(_ message: String) {
        guard retire() else { return }
        dispose()
        error(message)
    }

    private func dispose() {
        watchdog?.cancel()
        watchdog = nil
        if let stream {
            self.stream = nil
            try? stream.removeStreamOutput(self,type:.screen)
            stream.stopCapture(completionHandler:nil)
        }
        codec?.stop()
        codec = nil
    }

    private func open(_ screen: SCDisplay) {
        let filter = SCContentFilter(display:screen,excludingWindows:[])
        let scale = Double(filter.pointPixelScale)
        let w = Int((filter.contentRect.width * scale).rounded())
        let h = Int((filter.contentRect.height * scale).rounded())
        let (width,height) = Self.dimensions(w > 0 ? w : screen.width,h > 0 ? h : screen.height,viewport:viewport)
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.captureResolution = .best
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.itur_709
        // Leave room for jitter and ProMotion. The encoder consumes at most
        // one fresh surface per deadline, never duplicating idle frames.
        config.minimumFrameInterval = CMTime(value:1,timescale:DeskCadence(lightweight:lightweight,hz:viewport?.hz).rate * 2)
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = false
        config.captureMicrophone = false
        do {
            codec = try DeskH264(width:width,height:height,bitrate:bitrate,queue:queue,lightweight:lightweight,
                                 hz:viewport?.hz,limit:limit,
                                 counts:lightweight ? counts : nil,onFrame:{ [weak self] data,key,w,h in
                guard let self, self.active else { return }
                self.produced = true
                self.frames(data,key,w,h)
            },onError:{ [weak self] message in self?.fail(message) })
            guard active else { dispose(); return }
            let source = SCStream(filter:filter,configuration:config,delegate:self)
            try source.addStreamOutput(self,type:.screen,sampleHandlerQueue:queue)
            stream = source
            source.startCapture { [weak self,weak source] failure in
                guard let self, self.active else { source?.stopCapture(completionHandler:nil); return }
                if let failure {
                    let code = (failure as NSError).code
                    self.queue.async { self.fail("启动屏幕采集失败（\(code)），请核对录屏授权。") }
                }
            }
        } catch { fail((error as? DeskVideoError)?.errorDescription ?? "创建屏幕采集失败，请检查显示器。") }
    }

    func stream(_ stream: SCStream,didStopWithError error: Error) {
        let code = (error as NSError).code
        queue.async { [weak self] in self?.fail("屏幕采集已停止（\(code)）。") }
    }

    func stream(_ stream: SCStream,didOutputSampleBuffer sample: CMSampleBuffer,of type: SCStreamOutputType) {
        guard type == .screen, active, stream === self.stream, sample.isValid,
              let status = (CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false)
                            as? [[SCStreamFrameInfo:Any]])?.first?[.status] as? Int else { return }
        switch status {
        case SCFrameStatus.complete.rawValue, SCFrameStatus.started.rawValue:
            // A motionless display can be idle immediately after its first
            // image. Some starts are notifications only and have no image.
            if sample.dataReadiness == .ready, let buffer = sample.imageBuffer { codec?.submit(buffer) }
        case SCFrameStatus.blank.rawValue, SCFrameStatus.suspended.rawValue, SCFrameStatus.stopped.rawValue:
            fail("屏幕当前不可采集，已停止回传。")
        default: break
        }
    }
}
