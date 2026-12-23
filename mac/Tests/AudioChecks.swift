import Foundation
import CoreAudio

// Pure configuration and synthetic buffers. Never creates a HAL device or plays audio.
func testAudioProbe() throws {
    let config = audioProbeConfiguration(tapUID: "test-uid")
    guard config[kAudioAggregateDeviceTapAutoStartKey] as? Int == 0,
          config[kAudioAggregateDeviceIsPrivateKey] as? Bool == true,
          config[kAudioAggregateDeviceTapListKey] as? [[String: String]] == [[kAudioSubTapUIDKey: "test-uid"]]
    else { throw ProbeError("音频设备必须在静默中启动，并仅挂接指定的私有 Tap") }

    let meter = AudioProbeMeter()
    func feed(_ values: [Float]) {
        var copy = values
        copy.withUnsafeMutableBytes { bytes in
            let buffer = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count),
                                     mData: bytes.isEmpty ? nil : bytes.baseAddress)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
            meter.consume(&list)
        }
    }
    guard meter.take().state == .noCallback else { throw ProbeError("初始回调状态错误") }
    feed([])
    feed([.nan, .infinity])
    let empty = meter.take()
    guard empty.state == .noSamples, empty.callbacks == 2 else { throw ProbeError("无效缓冲被误判为就绪") }
    feed([0, 0])
    let silence = meter.take()
    guard silence.state == .silent, silence.samples == 2 else { throw ProbeError("静音 PCM 应视为有效样本") }
    feed([0.001])
    guard meter.take().state == .weak else { throw ProbeError("电平门限判定错误") }
    feed([0.2, -0.75])
    feed([.nan, 0.1])
    let signal = meter.take()
    guard signal.state == .signal, signal.peak == 0.75, signal.samples == 3,
          signal.callbacks == 2, meter.take().state == .noCallback
    else { throw ProbeError("电平或测量周期清零错误") }
}
