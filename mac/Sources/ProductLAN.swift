import Foundation
import Network

// Listen only on the selected interface, accept the approved UDP peer's IP,
// then require an authenticated hi before sending any display metadata.
@MainActor
final class ProductLAN {
    private let listener: NWListener
    private var connection: NWConnection?
    private let peer: String
    private var pending = 0
    private let accept: (Data) -> Bool
    private let ended: () -> Void

    init(local: LiveEndpoint, peer: LiveEndpoint, accept: @escaping (Data) -> Bool,
         ended: @escaping () -> Void) throws {
        self.peer = peer.ip
        self.accept = accept
        self.ended = ended
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host:.init(local.ip),port:.init(rawValue:local.port)!)
        listener = try NWListener(using:options)
        listener.newConnectionHandler = { [weak self] c in
            MainActor.assumeIsolated {
                guard let self, self.connection == nil, case let .hostPort(host,_) = c.endpoint,
                      case let .ipv4(address) = host, address == IPv4Address(self.peer) else {
                    c.cancel()
                    return
                }
                self.connection = c
                self.listener.cancel()
                c.start(queue:.main)
                self.read(4,header:true)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed = state { self?.ended() }
            }
        }
        listener.start(queue:.main)
    }

    private func read(_ size: Int, header: Bool) {
        connection?.receive(minimumIncompleteLength:size,maximumLength:size) { [weak self] data,_,_,error in
            MainActor.assumeIsolated {
                guard let self, self.connection != nil else { return }
                guard error == nil, let data, data.count == size else { self.ended(); return }
                if header {
                    let n = data.reduce(0) { $0*256 + Int($1) }
                    guard (28...8192).contains(n) else { self.ended(); return }
                    self.read(n,header:false)
                } else if self.accept(data) { self.read(4,header:true) }
                else { self.ended() }
            }
        }
    }

    func send(_ data: Data) -> Bool {
        guard let connection, pending < 8 else { return false }
        pending += 1
        var record = withUnsafeBytes(of:UInt32(data.count).bigEndian) { Data($0) }
        record.append(data)
        connection.send(content:record,completion:.contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.connection != nil else { return }
                self.pending -= 1
                if error != nil { self.ended() }
            }
        })
        return true
    }

    func stop() {
        listener.cancel()
        connection?.cancel()
        connection = nil
    }
}
