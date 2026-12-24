// Private loopback subprocess. The parent drains this pipe and never prints
// the invitation or temporary registration keys.
import Foundation

@main
struct PairingServiceCheck {
    static func main() async {
        do {
            guard let line = readLine() else { exit(1) }
            let config = try JSONDecoder().decode(PairingServiceClient.Config.self, from: Data(line.utf8))
            guard config.ip == "127.0.0.1" else { exit(1) }
            let invalid = try PairingServiceClient(.init(ip:config.ip, port:config.port,
                            pin:String(repeating:"0",count:64), token:config.token))
            do { _ = try await invalid.create(); exit(2) }
            catch PairingServiceClient.Failure.unavailable { }
            let client = try PairingServiceClient(config)
            let room = try await client.create()
            guard room.ttl == 120 else { exit(3) }
            let payload = ["invitation":room.invitation,"command":room.command]
            let response = try JSONEncoder().encode(payload)
            FileHandle.standardOutput.write(response+Data([10]))
            guard readLine() == "ACTIVATE", try await client.activate(room) == 60,
                  try await client.renew(room) == 60 else { exit(4) }
            print("ACTIVE")
            fflush(stdout)
            guard readLine() == "END" else { exit(5) }
            try await client.end(room)
            print("ENDED")
        } catch let known as PairingServiceClient.Failure {
            print("FIXTURE", known.localizedDescription)
            exit(6)
        } catch { exit(7) }
    }
}
