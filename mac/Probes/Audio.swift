import Foundation
import CoreAudio

// Accessed exclusively on the IOProc's serial queue. No logging, allocation, retention
// of PCM buffers or synchronous dispatch to another queue from the audio callback.
final class AudioProbeMeter {
    struct Reading {
        enum State { case noCallback, noSamples, silent, weak, signal }
        var callbacks = 0
        var samples = 0
        var peak: Float = 0
        var state: State {
            if callbacks == 0 { return .noCallback }
            if samples == 0 { return .noSamples }
            if peak == 0 { return .silent }
            return peak > 0.001 ? .signal : .weak
        }
    }
    private var reading = Reading()

    func consume(_ input: UnsafePointer<AudioBufferList>) {
        reading.callbacks += 1
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let values = data.assumingMemoryBound(to: Float.self)
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            for i in 0..<count {
                let value = abs(values[i])
                if value.isFinite {
                    reading.peak = max(reading.peak, value)
                    reading.samples += 1
                }
            }
        }
    }

    func take() -> Reading {
        defer { reading = Reading() }
        return reading
    }
}

func audioProbeConfiguration(tapUID: String) -> [String: Any] {
    [
        kAudioAggregateDeviceNameKey: "TouchProbes",
        kAudioAggregateDeviceUIDKey: "TouchProbes.\(UUID().uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        // A nonzero value waits for the first audio from a tapped process.
        // This test must start in silence, before asking anyone to play a clip.
        kAudioAggregateDeviceTapAutoStartKey: 0,
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]]
    ]
}

private func audioProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                           _ operation: String) throws -> CFTypeRef {
    var address = AudioObjectPropertyAddress(mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFTypeRef>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    try requireOK(status, operation)
    guard let value else { throw ProbeError("\(operation)返回空值，请勿播放") }
    return value.takeRetainedValue()
}

private func cleanup(_ status: OSStatus, _ operation: String) {
    if status != noErr { report("清理异常  \(operation)（\(status)），请现场检查本机声音。") }
}

func inspectAudio() throws {
    report("请先暂停所有播放。仅测试系统音频，可能需要授权。请等到就绪提示，仅播放一段 3 秒、低音量的非敏感短片。")
    report("静音效果尚未验证，存在短暂外放风险。最迟倒计时剩 5 秒时停播，退出或中止后会恢复本机播放。")
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    description.name = "TouchProbes"
    description.isPrivate = true
    description.muteBehavior = .mutedWhenTapped
    var tap = AudioObjectID(kAudioObjectUnknown)
    try requireOK(AudioHardwareCreateProcessTap(description, &tap), "创建系统音频 Tap，请核对权限")
    defer { cleanup(AudioHardwareDestroyProcessTap(tap), "移除音频 Tap") }
    try cancellation.check()

    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout.size(ofValue: format))
    var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    try requireOK(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "读取测试音格式")
    guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
          format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else {
        throw ProbeError("仅支持本机浮点 PCM 测量")
    }

    guard let uid = try audioProperty(tap, kAudioTapPropertyUID, "读取音频 Tap 标识") as? String,
          !uid.isEmpty else { throw ProbeError("音频 Tap 标识无效，请勿播放") }
    let properties = audioProbeConfiguration(tapUID: uid)
    var device = AudioDeviceID(kAudioObjectUnknown)
    try requireOK(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &device), "创建私有采集设备")
    defer { cleanup(AudioHardwareDestroyAggregateDevice(device), "移除私有采集设备") }
    guard let taps = try audioProperty(device, kAudioAggregateDevicePropertyTapList, "核对音频 Tap 挂接") as? [String],
          taps.count == 1, taps[0].caseInsensitiveCompare(uid) == .orderedSame else {
        throw ProbeError("采集设备未挂接预期的音频 Tap，请勿播放")
    }
    let queue = DispatchQueue(label: "TouchProbes.audio")
    let meter = AudioProbeMeter()
    var handler: AudioDeviceIOProcID?
    try requireOK(AudioDeviceCreateIOProcIDWithBlock(&handler, device, queue) { _, input, _, _, _ in
        meter.consume(input)
    }, "创建电平测量")
    guard let handler else { throw ProbeError("无法创建音频回调") }
    defer { cleanup(AudioDeviceDestroyIOProcID(device, handler), "释放音频回调") }
    try cancellation.check()
    try requireOK(AudioDeviceStart(device, handler), "启动系统音频采集")
    defer {
        cleanup(AudioDeviceStop(device, handler), "停止音频采集")
        report("音频试验结束。请确认已停播，核对本机声音已恢复。")
    }

    // Authorisation or the audio driver can fail after creating the tap.
    var callbacks = 0
    var ready = false
    for _ in 0..<30 {
        try cancellation.check()
        Thread.sleep(forTimeInterval: 0.1)
        let reading = queue.sync { meter.take() }
        callbacks += reading.callbacks
        if reading.samples > 0 { ready = true; break }
    }
    guard callbacks > 0 else { throw ProbeError("3 秒内未收到音频回调，请勿播放。请核对系统音频授权与输出设备") }
    guard ready else { throw ProbeError("3 秒内有 \(callbacks) 次回调，但没有有效音频样本，请勿播放。请核对采集设备的输入流") }
    try cancellation.check()
    report("采集就绪，已请求抑制外放。现在播放 3 秒短片，现场听内置或外接扬声器。")
    var heard = false
    var weak = false
    for remaining in (1...15).reversed() {
        if remaining == 7 { report("请立即停播，退出时本机外放将恢复。") }
        for _ in 0..<10 {
            try cancellation.check()
            Thread.sleep(forTimeInterval: 0.1)
        }
        let measurement = queue.sync { meter.take() }
        switch measurement.state {
        case .noCallback: throw ProbeError("音频回调中断，请立即停播")
        case .noSamples: throw ProbeError("收到回调但没有有效音频样本，请立即停播")
        case .silent: break
        case .weak: weak = true
        case .signal: heard = true
        }
        let level = measurement.peak > 0 ? String(format: "%.1f dBFS", 20 * log10(measurement.peak)) : "静音"
        report("剩余 \(remaining - 1) 秒  ·  系统峰值 \(level)")
    }
    guard heard else {
        throw ProbeError(weak ? "有微弱信号，未超过 −60 dBFS，请核对片源和输出设备"
                             : "采集样本全程为静音，请核对授权、片源和输出设备")
    }
    report("检测到系统音频。请现场核对电平是否随短片起止、扬声器是否无声。无法自动确认静音或区分其他系统声音。")
}
