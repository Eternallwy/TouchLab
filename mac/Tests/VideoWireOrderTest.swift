import CryptoKit
import Foundation

// Synthetic frames only. Check the bytes a receiver sees, including the
// encrypted indices, independently of the sender's word-sized XOR loops.
@main
struct VideoWireOrderTest {
    static let strideBytes = VideoWire.payload
    struct Packet {
        let index: Int
        let parity: Bool
        let bytes: [UInt8]
    }

    static func packets(_ wire: VideoWire, _ data: Data, keyframe: Bool, includeParity: Bool = true,
                        wide: Bool = false) -> [Packet] {
        let parts = (data.count-1)/strideBytes+1
        var packets = [Packet]()
        var stamp: UInt32?
        let ok = wire.fragments(data,id:42,keyframe:keyframe,width:1920,height:1080,
                                includeParity:includeParity,widePrediction:wide) { packet,index,parity in
            guard let box = try? AES.GCM.SealedBox(combined:packet),
                  let plain = try? AES.GCM.open(box,using:wire.key) else { fatalError("分片未通过认证") }
            precondition(plain.count >= 40 && packet.count == plain.count+28)
            plain.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                func u16(_ offset: Int) -> Int {
                    Int(UInt16(bigEndian:b.loadUnaligned(fromByteOffset:offset,as:UInt16.self)))
                }
                func u32(_ offset: Int) -> UInt32 {
                    UInt32(bigEndian:b.loadUnaligned(fromByteOffset:offset,as:UInt32.self))
                }
                precondition(u32(0) == 0x544c5631 && UInt64(bigEndian:b.loadUnaligned(fromByteOffset:4,as:UInt64.self)) == wire.client)
                precondition(u32(12) == wire.epoch && u32(16) == 42 && u32(20) == data.count)
                precondition(u16(24) == index && index < parts && u16(26) == parts)
                precondition(u16(28) == 1920 && u16(30) == 1080)
                precondition(b[32] == (keyframe ? 1 : 0) | (parity ? 2 : 0))
                precondition(b[33] == wire.display && b[34] == wire.count && b[35] == 0)
                if let stamp { precondition(u32(36) == stamp) } else { stamp = u32(36) }
            }
            let bytes = Array(plain.dropFirst(40))
            let start = index*strideBytes
            if parity {
                var expected = [UInt8](repeating:0,count:strideBytes)
                for i in start..<min(start+8*strideBytes,data.count) {
                    expected[(i-start)%strideBytes] ^= data[i]
                }
                precondition(bytes == expected,"校验片错误，起始片 \(index)，帧长 \(data.count)")
            } else {
                precondition(bytes.elementsEqual(data[start..<min(start+strideBytes,data.count)]))
            }
            packets.append(Packet(index:index,parity:parity,bytes:bytes))
            return true
        }
        precondition(ok)
        let indices = packets.filter { !$0.parity }.map(\.index)
        precondition(indices.sorted() == Array(0..<parts) && indices.last == parts-1)
        let parity = packets.filter(\.parity).map(\.index)
        precondition(parity.sorted() == (includeParity ? Array(stride(from:0,to:parts-1,by:8)) : []))
        return packets
    }

    // Each group can reconstruct exactly one missing data packet, and only
    // if its own parity survived. The decoder never sees the original bytes.
    static func restore(_ packets: [Packet], dropping: Range<Int>, size: Int) -> Data? {
        let parts = (size-1)/strideBytes+1
        var chunks = [[UInt8]?](repeating:nil,count:parts)
        var parity = [Int:[UInt8]]()
        for (position,p) in packets.enumerated() where !dropping.contains(position) {
            if p.parity { parity[p.index] = p.bytes }
            else { chunks[p.index] = p.bytes }
        }
        for first in stride(from:0,to:parts,by:8) {
            let group = first..<min(first+8,parts)
            let missing = group.filter { chunks[$0] == nil }
            if missing.isEmpty { continue }
            guard missing.count == 1, var recovered = parity[first] else { return nil }
            for index in group {
                guard let chunk = chunks[index] else { continue }
                for i in chunk.indices { recovered[i] ^= chunk[i] }
            }
            chunks[missing[0]] = recovered
        }
        var result = Data()
        for chunk in chunks { result.append(contentsOf:chunk!) }
        return result.prefix(size)
    }

    static func main() {
        let wire = VideoWire(key:SymmetricKey(size:.bits128),client:123,epoch:9,display:1,count:2)
        func geometry(_ width: UInt32 = 2880, hz: UInt32 = 144, spare: UInt32 = 0) -> Data {
            var b = Data()
            for n in [0x544c5231,0,123,0,77,9,width,1800,hz,spare] as [UInt32] {
                withUnsafeBytes(of:n.bigEndian) { b.append(contentsOf:$0) }
            }
            return try! AES.GCM.seal(b,using:wire.key).combined!
        }
        let size = geometry()
        func parse(_ packet: Data, epoch: UInt32 = 9, after: UInt64 = 0, latest: UInt64 = 77) -> VideoViewport? {
            VideoViewport.parse(packet,key:wire.key,client:123,epoch:epoch,after:after,through:latest)?.1
        }
        precondition(parse(size) == VideoViewport(width:2880,height:1800,hz:144))
        precondition(parse(size,epoch:8) == nil && parse(size,after:77) == nil)
        precondition(parse(size,latest:76) == nil && parse(size,latest:141) == nil)
        precondition(parse(geometry(0)) == nil && parse(geometry(hz:0)) == nil && parse(geometry(spare:1)) == nil)
        var damaged = size; damaged[15] ^= 1
        precondition(parse(damaged) == nil && parse(size.dropLast()) == nil)
        precondition(VideoFeedback.parse(size,key:wire.key,client:123) == nil)
        print("PASS   终端尺寸与反馈隔离，拒绝错代、重放、非法像素和损坏数据")
        func delivery(_ frame: UInt32 = 42, delay: UInt32 = 81, bytes: UInt32 = 120000, ms: UInt32 = 150) -> Data {
            var b = Data()
            for n in [0x544c5131,0,123,0,77,9,frame,delay,bytes,ms] as [UInt32] {
                withUnsafeBytes(of:n.bigEndian) { b.append(contentsOf:$0) }
            }
            return try! AES.GCM.seal(b,using:wire.key).combined!
        }
        func readDelivery(_ data: Data, epoch: UInt32 = 9, after: UInt64 = 76, through: UInt64 = 77) -> VideoDelivery? {
            VideoDelivery.parse(data,key:wire.key,client:123,epoch:epoch,after:after,through:through)
        }
        let sample = delivery()
        precondition(readDelivery(sample)?.frame == 42 && readDelivery(sample)?.delayMS == 81)
        precondition(readDelivery(sample)?.bytes == 120000 && readDelivery(sample)?.intervalMS == 150)
        precondition(readDelivery(sample,epoch:10) == nil && readDelivery(sample,after:77) == nil)
        precondition(readDelivery(sample,through:76) == nil && readDelivery(sample,through:81) == nil)
        precondition(readDelivery(delivery(0)) == nil && readDelivery(delivery(delay:5001)) == nil)
        precondition(readDelivery(delivery(bytes:0)) == nil && readDelivery(delivery(ms:501)) == nil)
        precondition(readDelivery(delivery(ms:79)) == nil && readDelivery(delivery(bytes:16000001)) == nil)
        var tampered = sample; tampered[25] ^= 1
        precondition(readDelivery(tampered) == nil && readDelivery(size) == nil && parse(sample) == nil)
        precondition(VideoFeedback.parse(sample,key:wire.key,client:123) == nil)
        print("PASS   TLQ1 送达反馈与授权回执隔离，损坏、重放、跨屏、越界和过期报告均拒绝")
        func missing(_ base: UInt32, _ mask: UInt64) -> Data {
            var b = Data()
            for n in [0x544c4e31,0,123,0,77,9,4,base,UInt32(mask>>32),UInt32(truncatingIfNeeded:mask)] as [UInt32] {
                withUnsafeBytes(of:n.bigEndian) { b.append(contentsOf:$0) }
            }
            return try! AES.GCM.seal(b,using:wire.key).combined!
        }
        func request(_ packet: Data, epoch: UInt32 = 9, after: UInt64 = 0, latest: UInt64 = 77) -> VideoRepair? {
            VideoRepair.parse(packet,key:wire.key,client:123,epoch:epoch,after:after,through:latest)
        }
        let mark: UInt64 = 1 | (1 << 63)
        let gap = missing(64,mark)
        precondition(request(gap)?.mask == mark && request(gap)?.base == 64 && request(gap)?.frame == 4)
        precondition(request(size) == nil && parse(gap) == nil && VideoFeedback.parse(gap,key:wire.key,client:123) == nil)
        precondition(request(gap,epoch:10) == nil && request(gap,after:77) == nil && request(gap,latest:76) == nil)
        precondition(request(missing(60,mark)) == nil && request(missing(0,0)) == nil)
        precondition(request(missing(0,0x1ffff)) == nil && request(missing(0,0xffff)) != nil)
        precondition(request(missing(1856,mark)) == nil && request(missing(1856,1)) != nil)
        print("PASS   补片只接受当前代际、近期回执、有效分组和至多 16 片")
        var state: UInt32 = 17
        let frame = Data((0..<(120*strideBytes)).map { _ in
            state = state &* 1664525 &+ 1013904223
            return UInt8(state >> 24)
        })
        for parts in [1,2,7,8,9,10,15,16,17,18,23,24,25,26,31,32,33,40,41,48,49] {
            let tail = parts%7+1
            let data = frame.prefix((parts-1)*strideBytes+tail)
            let emitted = packets(wire,data,keyframe:false)
            let ordered = packets(wire,data,keyframe:false,includeParity:false)
            precondition(ordered.map(\.index) == Array(0..<parts))
            precondition(restore(ordered,dropping:0..<0,size:data.count) == data)
            if parts%8 != 1 {
                let last = emitted.lastIndex { !$0.parity }!
                precondition(restore(emitted,dropping:last..<(last+1),size:data.count) == data)
            }
        }
        for parts in [8,16,24] {
            let data = frame.prefix(parts*strideBytes)
            let emitted = packets(wire,data,keyframe:true)
            for length in 1...3 {
                for start in 0...(emitted.count-length) {
                    let result = restore(emitted,dropping:start..<(start+length),size:data.count)
                    // Two groups cannot repair a three-packet burst.
                    precondition(length <= parts/8 ? result == data : result == nil,
                                 "\(parts) 片，连续丢 \(length) 包，起始位置 \(start)")
                }
            }
            // Abort on every data/parity callback, including the final one.
            for stop in 1...emitted.count {
                var seen = 0
                let ok = wire.fragments(data,id:42,keyframe:true,width:1920,height:1080) { _,_,_ in
                    seen += 1
                    return seen < stop
                }
                precondition(!ok && seen == stop)
            }
        }
        for parts in [25,26,31,32,40,48,56,63,64,65,72,80,88,95,96,97,120] {
            let data = frame.prefix(parts*strideBytes-5)
            let original = packets(wire,data,keyframe:false)
            let fast = packets(wire,data,keyframe:false,wide:true)
            let idr = packets(wire,data,keyframe:true,wide:true)
            let ordered = packets(wire,data,keyframe:false,includeParity:false,wide:true)
            precondition(ordered.map(\.index) == Array(0..<parts))
            precondition(idr.map(\.index) == original.map(\.index) && idr.map(\.parity) == original.map(\.parity))
            precondition(fast.count == original.count)
            precondition(fast.lastIndex { !$0.parity }! < original.lastIndex { !$0.parity }!)
            if parts <= 96 { precondition(fast.prefix(parts).allSatisfy { !$0.parity }) }
            else { precondition(fast.firstIndex(where: \.parity) == 24) }
            precondition(restore(fast,dropping:0..<0,size:data.count) == data)
            if parts%8 == 0 && parts <= 96 {
                // A full stripe must survive a burst that overlaps the
                // boundary between the last data and the first parity.
                for start in 0...parts {
                    precondition(restore(fast,dropping:start..<(start+parts/8),size:data.count) == data)
                }
            }
        }
        print("PASS   大预测帧先交付数据，保留全部纠错，关键帧和有序路径不变")
        print("PASS   视频交错分片、非整字尾包、校验、连续丢包恢复与发送中断")
    }
}
