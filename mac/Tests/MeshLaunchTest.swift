import Foundation
import Darwin

// Dummy enrollment data only. No helper is started and no address is dialed.
@main
struct MeshLaunchTest {
    static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("TouchLabMesh-"+UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:folder) }
        let file = folder.appendingPathComponent("config")
        let host = "host_TEST_"+String(repeating:"a",count:16)
        let pad = "pad-TEST-"+String(repeating:"b",count:16)
        let pin = String(repeating:"0123456789abcdef",count:4)
        func write(_ line: String, _ mode: mode_t = 0o600) throws {
            try Data((line+"\n").utf8).write(to:file)
            precondition(chmod(file.path,mode)==0)
        }
        func rejected(_ line: String, _ mode: mode_t = 0o600) throws {
            try write(line,mode)
            do {
                _ = try MeshLaunch.consume(path:file.path)
                fatalError("接受了无效的私网配置")
            } catch let error as LabFailure {
                precondition(!error.message.contains(host) && !error.message.contains(pad))
            }
        }

        let lan = try MeshLaunch.consume(path:nil)
        precondition(lan==nil)
        for mode in ["direct","relay","wan-auto","wan-direct","wan-relay"] {
            let wan = mode.hasPrefix("wan-")
            let fields = [mode,"23456",mode=="wan-auto" ? "1.2.3.4" : "192.168.1.9",wan ? pin : "192.168.1.12"]
            let args = fields.joined(separator:" ")
            try write(args+" "+host+" "+pad)
            guard let config = try MeshLaunch.consume(path:file.path) else { fatalError("没有读到私网配置") }
            precondition(config.command=="host "+args+" "+host)
            let version = wan ? "TL3" : "TL2"
            precondition(config.invitation==version+"|"+fields.joined(separator:"|")+"|"+pad+"|")
            precondition(config.phone?.ip==(wan ? nil : "192.168.1.12"))
            precondition(!config.lightweight && !config.automaticTLS)
            precondition(!config.routePolicy.contains("Cloudflare"))
            let ports = ["TOUCHLAB_ORIGIN_PORT":"1","TOUCHLAB_PROXY_PORT":"65535"]
            let vars = ports.merging(["TOUCHLAB_MESH_FILE":file.path,"DO_NOT_FORWARD":host]) { a,_ in a }
            let forwarded = try config.portEnvironment(vars)
            let omitted = try config.portEnvironment([:])
            precondition(forwarded == (wan ? ports : [:]) && omitted.isEmpty)
            for field in ports.keys {
                for value: String? in [nil,"","0","01","+1","65536","80:443","10\n","localhost"] {
                    var invalid = ports
                    invalid[field] = value
                    let checked = try? config.portEnvironment(invalid)
                    precondition(wan ? checked == nil : checked == [:])
                }
            }
            precondition(!fm.fileExists(atPath:file.path))
            do {
                _ = try MeshLaunch.consume(path:file.path)
                fatalError("指定文件已过期，不能退回局域网")
            } catch is LabFailure {}
        }

        func line(_ server: String, _ hash: String, _ port: String = "443") -> String {
            "wan-auto "+port+" "+server+" "+hash+" "+host+" "+pad
        }
        for addr in ["0.0.0.0","0.1.2.3","127.0.0.1","127.1.2.3","169.254.1.2",
                     "100.64.0.0","100.127.255.255","192.0.0.1","192.0.2.3","198.18.1.2",
                     "198.19.255.255","198.51.100.89","203.0.113.9",
                     "224.0.0.1","240.1.2.3","255.255.255.255","1.2.3.04","1.2.3.256","::1","localhost"] {
            try rejected(line(addr,pin))
        }
        for digest in [pin.uppercased(),String(pin.dropLast()),pin+"a",String(repeating:"g",count:64)] {
            try rejected(line("10.0.0.2",digest))
        }
        for port in ["0","65536","0443","+443"] { try rejected(line("10.0.0.2",pin,port)) }
        let valid = line("10.0.0.2",pin)
        try rejected(valid,0o644)
        try rejected(valid+"\n"+valid)
        try rejected(valid.replacingOccurrences(of:pad,with:host))
        try rejected(valid.replacingOccurrences(of:"wan-auto",with:"direct"))
        try rejected("direct 443 1.2.3.4 10.0.0.2 "+host+" "+pad)
        print("PASS   TL2、TL3 三种线路、一次性配置、指纹与地址校验、密钥隔离与双端口转交范围")

        let label = String(repeating:"a",count:63)
        let longest = label+"."+String(repeating:"7",count:52)+".pinggy.io"
        precondition(longest.utf8.count == 126)
        let ports = ["TOUCHLAB_ORIGIN_PORT":"12345","TOUCHLAB_PROXY_PORT":"23456"]
        for mode in ["wan-relay","wan-auto"] {
            let route = mode+" 443 1.2.3.4 "+pin+" "+host+" "+pad
            for name in ["1.pinggy.io","a-b.pinggy-free.link","a.123.b7.pinggy.link",longest] {
                try write(route+" "+name)
                guard let config = try MeshLaunch.consume(path:file.path) else { fatalError("未读到 TL4 配置") }
                let forwarded = try config.portEnvironment(ports)
                precondition(config.phone == nil && forwarded == ports && config.lightweight)
                precondition(config.command=="host \(mode) 443 1.2.3.4 \(pin) \(host) \(name)")
                precondition(config.invitation=="TL4|\(mode)|443|1.2.3.4|\(pin)|\(pad)|\(name)|")
                precondition(config.routePolicy.contains("Cloudflare STUN") == (mode == "wan-auto"))
                precondition(config.automaticTLS == (mode == "wan-auto"))
                precondition(config.routePolicy.contains("仅中继") == (mode == "wan-relay"))
                precondition(!config.routePolicy.contains(host) && !config.routePolicy.contains(pad))
                precondition(!fm.fileExists(atPath:file.path))
                var duplicate = ports
                duplicate["TOUCHLAB_PROXY_PORT"] = duplicate["TOUCHLAB_ORIGIN_PORT"]
                let invalid = try? config.portEnvironment(duplicate)
                precondition(invalid == nil)
            }
            for invalid in ["",".pinggy.io","pinggy.io","pinggy-free.link","testpinggy.link","bad.gy",
                            "a.pinggy.io.evil","a.pinggy.io.","a.Pinggy.io","A.pinggy.io","a..pinggy.io",
                            "x.-a.pinggy.link","x.a-.pinggy.io","a_b.pinggy.link","a|b.pinggy.link",
                            "u@a.pinggy.io","a.pinggy.io:443","a.pinggy.io extra","a\nb.pinggy.io",
                            label+"a.pinggy.io",longest.replacingOccurrences(of:".7",with:".77")] {
                try rejected(route+" "+invalid)
            }
            try rejected(route.replacingOccurrences(of:" 443 ",with:" 8443 ")+" x.pinggy.io")
            try rejected(route.replacingOccurrences(of:pin,with:pin.uppercased())+" x.pinggy.io")
            try rejected(route.replacingOccurrences(of:"1.2.3.4",with:"127.0.0.1")+" x.pinggy.io")
        }
        try rejected("wan-direct 443 1.2.3.4 "+pin+" "+host+" "+pad+" x.pinggy.io")
        try rejected("relay 443 10.0.0.2 10.0.0.3 "+host+" "+pad+" x.pinggy.io")
        try rejected("direct 443 10.0.0.2 10.0.0.3 "+host+" "+pad+" x.pinggy.io")
        print("PASS   TL4 自动与仅中继、轻量画面、端口、域名与长度边界、主机命令与配对字段")

        for marker in ["ip","udp"] {
            for port in ["443","1024","8443","65535"] {
                try write(line("1.2.3.4",pin,port)+" "+marker)
                guard let config = try MeshLaunch.consume(path:file.path) else { fatalError("未读到自管中继配置") }
                precondition(config.lightweight && config.automaticTLS && config.phone == nil)
                precondition(config.udp == (marker == "udp"))
                precondition(config.command=="host wan-auto \(port) 1.2.3.4 \(pin) \(host) \(marker)")
                precondition(config.invitation=="TL4|wan-auto|\(port)|1.2.3.4|\(pin)|\(pad)|\(marker)|")
                let forwarded = try config.portEnvironment(ports)
                precondition(forwarded == ports && config.routePolicy.contains("Cloudflare STUN"))
            }
            for addr in ["10.0.0.1","172.16.0.1","172.31.255.254","192.168.1.3","127.0.0.1",
                         "100.64.0.1","169.254.1.9","198.51.100.1","224.0.0.1","1.02.3.4","::1"] {
                try rejected(line(addr,pin)+" "+marker)
            }
            for port in ["0","22","80","442","444","1023","65536","0443","+443"] {
                try rejected(line("1.2.3.4",pin,port)+" "+marker)
            }
            for mode in ["wan-relay","wan-direct","relay","direct"] {
                try rejected(line("1.2.3.4",pin).replacingOccurrences(of:"wan-auto",with:mode)+" "+marker)
            }
            try rejected(line("1.2.3.4",pin.uppercased())+" "+marker)
        }
        for marker in ["IP","Ip","ip.","ip:443","ip extra","1.2.3.4","UDP","udp:443","udp extra"] {
            try rejected(line("1.2.3.4",pin)+" "+marker)
        }
        print("PASS   自管中继仅允许自动选路、公网 IPv4、指定端口和严格指纹")

        var old = MeshDatagrams(enabled:false)
        precondition(old.canStart && !old.begin("UDP 1") && !old.expect(0))
        precondition(old.helperEnvironment(reporting:true).isEmpty)
        precondition(old.relayCeiling(reporting:false,configuredPace:nil) == nil)
        var udp = MeshDatagrams(enabled:true)
        precondition(udp.helperEnvironment(reporting:false) == ["TOUCHLAB_ROUTE_STATS":"1"])
        precondition(udp.helperEnvironment(reporting:true) == ["TOUCHLAB_ROUTE_STATS":"1","TOUCHLAB_P2P_STATS":"1"])
        precondition(!udp.canStart && !udp.expect(0))
        for invalid in ["UDP","UDP  0","UDP 2","UDP 01","UDP 1 0"] { precondition(!udp.begin(invalid)) }
        precondition(udp.begin("UDP 1") && udp.canStart && !udp.begin("UDP 0"))
        let stats = ["UDPSTATS","10","15","0"]
        precondition(!udp.record(stats) && udp.expect(25) && !udp.expect(25))
        for invalid in ["STATS 10 15 0","UDPSTATS 10 15 2","UDPSTATS 10 15 0 extra","UDPSTATS +10 15 0",
                        "UDPSTATS 10 015 0","UDPSTATS 10 16 1","UDPSTATS 18446744073709551615 26 0"] {
            precondition(!udp.record(invalid.components(separatedBy:" ")))
        }
        precondition(udp.record(stats) && udp.fast == false && udp.report == "TL_PHASE mac-udp 10 15 0")
        precondition(udp.expect(25) && !udp.record(["UDPSTATS","9","16","0"]))
        precondition(!udp.record(["UDPSTATS","11","14","0"]))
        precondition(udp.record(["UDPSTATS","10","15","1"]) && udp.fast == true)
        precondition(udp.status.contains("UDP 10 B") && udp.status.contains("TCP 15 B"))
        let routeSample = ["ROUTE","1","1","5","0","1","0"]
        precondition(!udp.selectedDirect && old.routeReport(routeSample)==nil)
        for invalid in ["ROUTE 0 0 0 0 0", "ROUTE 0 0 0 0 0 0 extra", "ROUTE 00 0 0 0 0 0",
                        "ROUTE +1 0 0 0 0 0", "ROUTE 1234567890123 1 0 0 1 0",
                        "ROUTE 1 0 0 0 1 0", "ROUTE 2 2 0 0 2 0", "ROUTE 1 1 0 0 0 1"] {
            precondition(udp.routeReport(invalid.components(separatedBy:" "))==nil)
        }
        precondition(udp.selection == "待确认" && udp.relayCeiling(reporting:false,configuredPace:nil) == 7_600_000)
        let p2p = ["P2P","1","2","7","1","2","1"]
        precondition(udp.p2pReport(p2p)==nil)
        precondition(udp.routeReport(routeSample)=="TL_PHASE mac-route 1 1 5 0 1 0")
        precondition(udp.selection == "P2P 直连" && udp.relayCeiling(reporting:false,configuredPace:nil) == nil)
        precondition(udp.relayCeiling(reporting:true,configuredPace:4_000_000) == nil)
        for invalid in ["P2P 1 0 7 1 2 3", "P2P 1 0 7 1 2 1 extra", "P2P +1 0 7 1 2 1"] {
            precondition(udp.p2pReport(invalid.components(separatedBy:" "))==nil)
        }
        precondition(udp.p2pReport(p2p)=="TL_PHASE mac-p2p 1 2 7 1 2 1" && udp.p2pReport(p2p)==nil)
        precondition(udp.routeReport(routeSample)==nil && udp.expect(25) && udp.routeReport(routeSample)==nil)
        precondition(udp.record(stats) && udp.routeReport(["ROUTE","1","1","4","0","1","0"])==nil)
        precondition(udp.routeReport(routeSample) != nil)
        precondition(udp.p2pReport(["P2P","0","0","6","1","0","0"])==nil)
        precondition(udp.p2pReport(["P2P","0","0","8","1","0","0"]) != nil)
        precondition(udp.selectedDirect && udp.expect(25) && udp.record(stats))
        precondition(udp.routeReport(["ROUTE","1","1","6","0","1","1"]) != nil && !udp.selectedDirect)
        precondition(udp.selection == "备用私网通道" && udp.relayCeiling(reporting:false,configuredPace:nil) == 7_600_000)
        precondition(udp.relayCeiling(reporting:true,configuredPace:4_000_000) == 4_000_000)
        // With no lab diagnostics a fast relay is still capped. One direct
        // ping cannot lift the cap. Upgrading cannot change received bytes.
        var normal = MeshDatagrams(enabled:true)
        let fast = ["UDPSTATS","10","15","1"]
        precondition(normal.begin("UDP 1") && normal.expect(25) && normal.record(fast))
        precondition(normal.routeReport(["ROUTE","1","0","2","0","0","0"]) != nil)
        precondition(normal.selection == "UDP 中继" && normal.relayCeiling(reporting:false,configuredPace:nil) == 7_600_000)
        precondition(normal.expect(25) && normal.record(fast) && normal.routeReport(routeSample) != nil)
        precondition(normal.status.contains("本端视频选路 · P2P 直连") && normal.status.contains("UDP 10 B  TCP 15 B"))
        precondition(normal.relayCeiling(reporting:false,configuredPace:nil) == nil)
        precondition(normal.expect(25) && normal.record(fast))
        precondition(normal.routeReport(["ROUTE","1","1","6","0","1","1"]) != nil)
        precondition(normal.selection == "UDP 中继" && normal.relayCeiling(reporting:false,configuredPace:nil) == 7_600_000)
        print("PASS   普通会话按选路切换中继限速，P2P 探测与接收字节分开显示")
        print("PASS   UDP 快速路径与收包计数独立，拒绝越序、溢出、倒退和不匹配的中继统计")

        for flags in ["0 0", "1 0", "1 1"] {
            let input = "DISCOVERY "+flags
            let output = LiveMesh.Phase.discovery(input,automaticTLS:true)
            precondition(output?.rawValue == "mac-discovery "+flags)
            precondition(LiveMesh.Phase.discovery(input,automaticTLS:false) == nil)
        }
        for invalid in ["DISCOVERY","DISCOVERY 1","DISCOVERY 0 1","DISCOVERY 1 2","DISCOVERY 1 １",
                        "DISCOVERY 1 00","DISCOVERY 1 -1","DISCOVERY  1 1",
                        "DISCOVERY 1 1 "+host,"DISCOVERY 1 0 1.2.3.4","READY 0 0"] {
            precondition(LiveMesh.Phase.discovery(invalid,automaticTLS:true) == nil)
        }
        print("PASS   仅 TL4 自动模式上报固定的两项发现标志")

        var traffic = MeshTraffic()
        func sample(_ line: String, _ expected: String) {
            precondition(traffic.record(line.components(separatedBy:" ")))
            precondition(traffic.route == expected)
        }
        sample("STATS 0 0 0","待确认")
        sample("STATS 0 20 0","中继")
        sample("STATS 20 20 0","直连")
        sample("STATS 20 20 0","直连")
        sample("STATS 30 30 0","混合")
        sample("STATS 30 40 0","中继")
        sample("STATS 30 40 8","其他")
        sample("STATS 31 40 9","混合")
        sample("STATS 34 40 9","直连")
        let last = traffic.report
        precondition(last == "MAC_MESH direct=34 relay=40 other=9")
        for malformed in ["STATS 0 40 9","STATS 34 39 9","STATS 34 40 8","STATS 34 40",
                          "STATS +50 50 9","STATS 18446744073709551616 50 9","STATS 34 40 9 "+host] {
            precondition(!traffic.record(malformed.components(separatedBy:" ")))
            precondition(traffic.report == last && traffic.route == "直连")
        }
        print("PASS   仅按最近非空收包增量显示线路，支持中继、直连、混合与回退")
    }
}
