import Foundation
import CoreGraphics

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func requireOK(_ code: OSStatus, _ operation: String) throws {
    guard code == noErr else { throw ProbeError("\(operation)失败（\(code)）") }
}

func report(_ message: String) {
    print(message)
    fflush(stdout)
}

// The probes never persist a frame, audio samples, window titles or raw framework errors.
func explain(_ error: Error) -> String {
    if let diagnosis = error as? ProbeError { return diagnosis.description }
    let ns = error as NSError
    return "\(ns.domain)（\(ns.code)）"
}

func onlineDisplays() throws -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
        throw ProbeError("未发现在线显示器")
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count > 0 else {
        throw ProbeError("无法读取显示器列表")
    }
    return Array(ids.prefix(Int(count)))
}

func displayName(_ id: CGDirectDisplayID) -> String {
    "\(CGDisplayIsBuiltin(id) != 0 ? "内屏" : "其他屏") #\(id)"
}

func isLocked() -> Bool {
    // This session dictionary key is undocumented. Never start a locked test if absent.
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
}

func inspectSystem() throws {
    var size = 0
    var chip = "arm64"
    if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 {
        var buffer = [CChar](repeating: 0, count: size)
        if sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 {
            chip = String(cString: buffer)
        }
    }
    report("\(chip)  ·  macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    report("屏幕录制预检  \(CGPreflightScreenCaptureAccess() ? "已授权" : "未确认授权")。系统音频权限仅在手动测试时验证。")
    for id in try onlineDisplays() {
        let rect = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let resolution = mode.map { "\($0.pixelWidth)×\($0.pixelHeight)" } ?? "未知"
        var flags = [CGDisplayIsActive(id) != 0 ? "活动" : "非活动"]
        if CGDisplayIsMain(id) != 0 { flags.append("主屏") }
        if CGDisplayIsInMirrorSet(id) != 0 { flags.append("镜像") }
        if CGDisplayIsAsleep(id) != 0 { flags.append("已熄屏") }
        report("\(displayName(id))  \(flags.joined(separator: "、"))  位置 (\(Int(rect.minX)),\(Int(rect.minY)))  布局 \(Int(rect.width))×\(Int(rect.height))  当前模式像素 \(resolution)")
    }
}
