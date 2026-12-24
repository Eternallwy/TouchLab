import CryptoKit
import Darwin
import Foundation

// Real Swift listener and Java wire formats. No real display or injection.
@main @MainActor
struct ProductLoop {
    static func main() async throws {
        let secret = SymmetricKey(size:.bits128)
        let key = secret.withUnsafeBytes { $0.map { String(format:"%02x",$0) }.joined() }
        let host = LiveEndpoint(host:inet_addr("127.0.0.1"))
        var cipher = ProductWire(secret:secret,client:11)
        var udp: LiveSocket!
        var lan: ProductLAN!
        var edited = false
        var directed = false
        udp = try LiveSocket(host) {
            udp.read { _,data in
                if let packet = LivePacket.fromClient(data,key:secret) {
                    directed = packet.kind == .active && packet.swipeEpoch == 18 && packet.client == 11
                }
            }
        }
        lan = try ProductLAN(local:udp.local,peer:host,accept:{ data in
            guard let msg = cipher.open(data) else { return false }
            if msg.t == "hi" {
                return lan.send(cipher.seal("target",["epoch":18,"id":1,"token":1])!)
            }
            guard msg.t == "edit", msg.seq == 1, msg.epoch == 18,
                  msg.text == "北京🇨🇳", msg.op == "insert" else { return false }
            edited = true
            return lan.send(cipher.seal("edited",["ok":true,"seq":1])!)
        },ended:{})
        let pair = "TL1|127.0.0.1|\(udp.local.port)|\(key)\n"
        let java = Process()
        java.executableURL = URL(fileURLWithPath:CommandLine.arguments[1])
        java.arguments = ["-ea","-cp",CommandLine.arguments[2],"dev.leo.touchlab.ProductProbe"]
        let pipe = Pipe()
        java.standardInput = pipe
        try await Task.sleep(nanoseconds:150_000_000)
        try java.run()
        try pipe.fileHandleForWriting.write(contentsOf:Data(pair.utf8))
        try pipe.fileHandleForWriting.close()
        for _ in 0..<500 {
            try await Task.sleep(nanoseconds:20_000_000)
            if !java.isRunning { break }
        }
        if java.isRunning { java.terminate(); throw LabFailure("TLP1 timeout") }
        guard java.terminationStatus == 0, edited, directed else { throw LabFailure("TLP1 mismatch") }
        lan.stop()
        udp.stop()
        print("TLP1 Swift ↔ Java · LAN 有序流、中文与 emoji、独立三指 UDP 通过")
    }
}
