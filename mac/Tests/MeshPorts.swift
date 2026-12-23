#if LOOPBACK_TEST && MESH_TEST
import Darwin
import Foundation

// The parent process owns two loopback UDP fronts. Exchange only port
// numbers over the pipe. The invitation stays on the Swift-to-Java pipe.
@MainActor
enum MeshPorts {
    private static var control: UInt16?
    private static var video: UInt16?
    private static var enabled = false

    // Start only after VideoLoop's independent socket and pacing checks.
    static func start() { enabled = true }

    static func advertise(_ bound: UInt16, host: UInt32) throws -> UInt16 {
        guard enabled else { return bound }
        guard host == inet_addr("127.0.0.1"), bound != 0, video == nil else {
            throw LabFailure("预演映射仅支持一组本机控制与视频端口")
        }
        let role = control == nil ? "control" : "video"
        print("TOUCHLAB_MAP \(role) \(bound)")
        guard fflush(stdout) == 0, let line = readLine(),
              (1...5).contains(line.utf8.count), line.utf8.allSatisfy({ (48...57).contains($0) }),
              let mapped = UInt16(line), mapped > 0, mapped != bound, mapped != control else {
            throw LabFailure("预演端口映射无效或与现有端口冲突")
        }
        if control == nil { control = mapped } else { video = mapped }
        return mapped
    }
}
#endif
