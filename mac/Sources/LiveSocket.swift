import Darwin
import Foundation

struct LiveEndpoint: Equatable {
    let host: UInt32 // network byte order
    var port: UInt16 = 0 // host byte order
    var ip: String {
        let word = UInt32(bigEndian:host)
        return [24,16,8,0].map { String((word >> $0) & 255) }.joined(separator:".")
    }
    var isPrivate: Bool {
        let a = UInt32(bigEndian:host)
        return a >> 24 == 10 || a >> 20 == 0xac1 || a >> 16 == 0xc0a8
    }
    var socketAddress: sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = host
        return addr
    }

    static func localNetwork() -> LiveEndpoint? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var choices: [(String,LiveEndpoint)] = []
        var link = list
        while let info = link?.pointee {
            link = info.ifa_next
            guard info.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let ptr = info.ifa_addr, ptr.pointee.sa_family == AF_INET else { continue }
            let name = String(cString:info.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            let ep = LiveEndpoint(host:ptr.withMemoryRebound(to:sockaddr_in.self,capacity:1) {
                $0.pointee.sin_addr.s_addr
            })
            if ep.isPrivate { choices.append((name,ep)) }
        }
        return choices.first { $0.0 == "en0" }?.1 ?? choices.first?.1
    }
}

// One non-blocking bound IPv4 socket. Bind to the chosen interface address,
// never a wildcard. Reads and the gesture sink share one serial queue.
@MainActor
final class LiveSocket {
    #if LOOPBACK_TEST && VIDEO_TEST && DEVICE_TEST
    // Only the synthetic device probe can suspend both control channels.
    static var deviceDrop: ((UInt16) -> Void)?
    #endif
    let local: LiveEndpoint
    private let fd: Int32
    private let source: DispatchSourceRead
    // One spare byte distinguishes oversized datagrams from an exact record.
    private var buffer = [UInt8](repeating:0,count:89)
    private let loopback: Bool

    init(_ endpoint: LiveEndpoint, readable: @escaping () -> Void) throws {
        let sock = Darwin.socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP)
        guard sock >= 0 else { throw LabFailure("无法创建局域网接收端") }
        var sa = endpoint.socketAddress
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to:&sa) { p in
            p.withMemoryRebound(to:sockaddr.self,capacity:1) {
                Darwin.bind(sock,$0,n) == 0 && Darwin.getsockname(sock,$0,&n) == 0
            }
        }
        guard bound, fcntl(sock,F_SETFL,O_NONBLOCK) == 0, fcntl(sock,F_SETFD,FD_CLOEXEC) == 0 else {
            _ = Darwin.close(sock)
            throw LabFailure("局域网监听失败，请核对网络后重新配对。")
        }
        var port = UInt16(bigEndian:sa.sin_port)
        #if LOOPBACK_TEST && MESH_TEST
        do {
            port = try MeshPorts.advertise(port, host:endpoint.host)
        } catch {
            _ = Darwin.close(sock)
            throw error
        }
        #endif
        local = LiveEndpoint(host:endpoint.host,port:port)
        loopback = endpoint.host == inet_addr("127.0.0.1")
        fd = sock
        source = DispatchSource.makeReadSource(fileDescriptor:sock,queue:.main)
        source.setEventHandler(handler:readable)
        source.setCancelHandler { _ = Darwin.close(sock) }
        source.resume()
    }
    deinit { source.cancel() }
    func stop() { source.cancel() }

    // A background video writer owns its own reference to this specific
    // socket. A late send can never target a recycled descriptor.
    func videoDescriptor() throws -> Int32 {
        guard !source.isCancelled else { throw LabFailure("画面通道已关闭。") }
        let copy = fcntl(fd,F_DUPFD_CLOEXEC,0)
        guard copy >= 0 else { throw LabFailure("无法打开画面发送通道。") }
        return copy
    }

    func read(_ consume: (LiveEndpoint,Data) -> Void) {
        // Never monopolize the UI thread on a flood of invalid packets.
        for _ in 0..<32 {
            if source.isCancelled { return }
            var sa = sockaddr_in()
            var n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let size = withUnsafeMutablePointer(to:&sa) { p in
                p.withMemoryRebound(to:sockaddr.self,capacity:1) {
                    Darwin.recvfrom(fd,&buffer,89,0,$0,&n)
                }
            }
            if size < 0 { return }
            guard size == 68 || size == 88 else { continue }
            let ep = LiveEndpoint(host:sa.sin_addr.s_addr,port:UInt16(bigEndian:sa.sin_port))
            guard loopback ? ep.host == local.host : ep.isPrivate else { continue }
            #if LOOPBACK_TEST && VIDEO_TEST && DEVICE_TEST
            if let drop = Self.deviceDrop { drop(local.port); continue }
            #endif
            consume(ep,Data(buffer.prefix(size)))
        }
    }
    func write(_ data: Data, to target: LiveEndpoint) {
        #if LOOPBACK_TEST && VIDEO_TEST && DEVICE_TEST
        if let drop = Self.deviceDrop { drop(local.port); return }
        #endif
        var sa = target.socketAddress
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to:&sa) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { addr in
                data.withUnsafeBytes { Darwin.sendto(fd,$0.baseAddress,data.count,0,addr,size) }
            }
        }
    }
}
