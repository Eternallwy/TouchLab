import CryptoKit
import Foundation

// TLQ1 describes a receiver interval, not a receipt or a subscription.
// Sequence references a recent ordinary feedback datagram of this epoch.
struct VideoDelivery {
    let sequence: UInt64
    let frame: UInt32
    let delayMS, bytes, intervalMS: Int

    static func parse(_ data: Data, key: SymmetricKey, client: UInt64, epoch: UInt32,
                      after previous: UInt64, through latest: UInt64) -> Self? {
        guard data.count == 68, let box = try? AES.GCM.SealedBox(combined:data),
              let plain = try? AES.GCM.open(box,using:key), plain.count == 40 else { return nil }
        return plain.withUnsafeBytes { b -> Self? in
            func u32(_ i:Int) -> UInt32 { UInt32(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt32.self)) }
            func u64(_ i:Int) -> UInt64 { UInt64(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt64.self)) }
            let seq = u64(12), frame = u32(24)
            let delay = Int(u32(28)), bytes = Int(u32(32)), ms = Int(u32(36))
            guard u32(0) == 0x544c5131, u64(4) == client, u32(20) == epoch,
                  seq > previous, seq <= latest, latest-seq < 4,
                  frame > 0, frame <= Int32.max, delay <= 5000,
                  (1...16_000_000).contains(bytes), (80...500).contains(ms) else { return nil }
            return Self(sequence:seq,frame:frame,delayMS:delay,bytes:bytes,intervalMS:ms)
        }
    }
}

// A missing-fragment report refers to a recent ordinary feedback message.
// It never renews a subscription or changes the selected display.
struct VideoRepair {
    let sequence: UInt64
    let frame: UInt32
    let base: Int
    let mask: UInt64

    static func parse(_ data: Data, key: SymmetricKey, client: UInt64, epoch: UInt32,
                      after previous: UInt64, through latest: UInt64) -> Self? {
        guard data.count == 68, let box = try? AES.GCM.SealedBox(combined:data),
              let plain = try? AES.GCM.open(box,using:key), plain.count == 40 else { return nil }
        return plain.withUnsafeBytes { b -> Self? in
            func u32(_ i:Int) -> UInt32 { UInt32(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt32.self)) }
            func u64(_ i:Int) -> UInt64 { UInt64(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt64.self)) }
            let seq = u64(12), frame = u32(24), base = Int(u32(28)), mask = u64(32)
            guard u32(0) == 0x544c4e31, u64(4) == client, u32(20) == epoch,
                  seq > previous, seq <= latest, latest-seq < 64, frame > 0,
                  base.isMultiple(of:64), mask != 0, mask.nonzeroBitCount <= 16,
                  (base+63-mask.leadingZeroBitCount)*VideoWire.payload < VideoWire.maxSize else { return nil }
            return Self(sequence:seq,frame:frame,base:base,mask:mask)
        }
    }
}

// A separate sealed report keeps old feedback, including display selection,
// unchanged. Geometry alone can never subscribe, acknowledge a frame or renew input.
struct VideoViewport: Equatable {
    let width, height, hz: Int
    var size: (width:Int,height:Int,hz:Int) { (width,height,hz) }

    static func parse(_ data: Data, key: SymmetricKey, client: UInt64, epoch: UInt32,
                      after previous: UInt64, through latest: UInt64) -> (UInt64,Self)? {
        guard data.count == 68, let box = try? AES.GCM.SealedBox(combined:data),
              let plain = try? AES.GCM.open(box,using:key), plain.count == 40 else { return nil }
        return plain.withUnsafeBytes { b -> (UInt64,Self)? in
            func u32(_ i:Int) -> UInt32 { UInt32(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt32.self)) }
            func u64(_ i:Int) -> UInt64 { UInt64(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt64.self)) }
            let seq = u64(12), width = Int(u32(24)), height = Int(u32(28)), hz = Int(u32(32))
            guard u32(0) == 0x544c5231, u64(4) == client, u32(20) == epoch,
                  seq > previous, seq <= latest, latest-seq < 64, u32(36) == 0,
                  (2...16384).contains(width), (2...16384).contains(height),
                  (1...1000).contains(hz) else { return nil }
            return (seq, Self(width:width,height:height,hz:hz))
        }
    }
}

// The invitation key never travels in a datagram. The direction-specific
// magic, identity, generation and all fragment metadata are inside GCM.
struct VideoFeedback {
    let sequence: UInt64
    let epoch, lastFrame, flags, lost, repaired: UInt32
    var wantsKey: Bool { flags & 1 != 0 }
    var wantsNextDisplay: Bool { flags & 2 != 0 }

    static func parse(_ data: Data, key: SymmetricKey, client: UInt64) -> Self? {
        guard data.count == 68, let box = try? AES.GCM.SealedBox(combined:data),
              let plain = try? AES.GCM.open(box,using:key), plain.count == 40 else { return nil }
        return plain.withUnsafeBytes { b -> Self? in
            func u32(_ i:Int) -> UInt32 { UInt32(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt32.self)) }
            func u64(_ i:Int) -> UInt64 { UInt64(bigEndian:b.loadUnaligned(fromByteOffset:i,as:UInt64.self)) }
            guard u32(0) == 0x544c4331, u64(4) == client, u64(12) > 0, u64(12) <= Int64.max,
                  u32(28) <= 3 else { return nil }
            return Self(sequence:u64(12),epoch:u32(20),lastFrame:u32(24),flags:u32(28),
                        lost:u32(32),repaired:u32(36))
        }
    }
}

struct VideoWire {
    static let payload = 1120
    static let maxSize = 2_097_152
    let key: SymmetricKey
    let client: UInt64
    let epoch: UInt32
    let display: UInt8
    let count: UInt8

    #if VIDEO_TEST && (BURST_TEST || DEVICE_TEST)
    // Give even small synthetic samples three full leading lanes. Append
    // an Annex B filler NAL without changing SPS/PPS or any slice.
    static func burstSample(_ sample: Data) -> Data {
        if sample.count > 32*payload { return sample }
        var unit = sample
        unit.append(contentsOf:[0,0,0,1,12])
        unit.append(Data(repeating:0xff,count:40*payload-unit.count-4))
        unit.append(0x80)
        return unit
    }
    #endif

    private func header(frame: UInt32, size: Int, index: Int, parts: Int, width: Int, height: Int,
                        flags: UInt8, stamp: UInt32) -> Data {
        var bytes = Data(capacity:40 + Self.payload)
        func put<T:FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of:value.bigEndian) { bytes.append(contentsOf:$0) }
        }
        put(UInt32(0x544c5631)); put(client); put(epoch); put(frame); put(UInt32(size))
        put(UInt16(index)); put(UInt16(parts)); put(UInt16(width)); put(UInt16(height))
        put(flags); put(display); put(count); put(UInt8(0)); put(stamp)
        return bytes
    }
    func status(_ seq: UInt64) -> Data? {
        let bytes = header(frame:0,size:0,index:0,parts:0,width:0,height:0,flags:count == 0 ? 4 : 5,
                           stamp:UInt32(truncatingIfNeeded:seq))
        return try? AES.GCM.seal(bytes,using:key).combined
    }

    // Keep IDRs at three interleaved groups: the receiver's repair frontier
    // relies on that bound. A large fast prediction can interleave its last
    // twelve groups at once. All data then precedes the final parity train.
    func fragments(_ data: Data, id: UInt32, keyframe: Bool, width: Int, height: Int,
                   includeParity: Bool = true, widePrediction: Bool = false,
                   emit: (Data, Int, Bool) -> Bool) -> Bool {
        guard id > 0, data.count > 0, data.count <= Self.maxSize,
              (2...4096).contains(width), (2...4096).contains(height) else { return false }
        let stamp = UInt32(truncatingIfNeeded:DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let chunk = Self.payload
        let parts = (data.count + chunk - 1) / chunk
        func make(_ index: Int, _ redundant: Bool, _ src: UnsafeRawBufferPointer) -> Bool {
            var bytes = header(frame:id,size:data.count,index:index,parts:parts,width:width,height:height,
                               flags:(keyframe ? 1 : 0) | (redundant ? 2 : 0),stamp:stamp)
            bytes.append(contentsOf:src)
            guard let box = try? AES.GCM.seal(bytes,using:key).combined else { return false }
            return emit(box,index,redundant)
        }
        return data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) -> Bool in
            // The ordered 443 route can send predictions in order without
            // the extra 1120-byte XOR payload for a short final group.
            if !includeParity {
                for index in 0..<parts {
                    let lo = index * chunk
                    let end = min(data.count,lo+chunk)
                    if !make(index,false,UnsafeRawBufferPointer(rebasing:raw[lo..<end])) { return false }
                }
                return true
            }
            var base = 0
            while base < parts {
                let groups = (parts-base+7)/8
                let lanes = widePrediction && !keyframe && groups <= 12
                    ? groups : (groups == 4 ? 2 : min(groups,3))
                var parity = [UInt64](repeating:0,count:lanes*chunk/8)
                for round in 0..<8 {
                    for lane in 0..<lanes {
                        let first = base + lane*8
                        let count = min(8,parts-first)
                        // End a short lane on the last round. VideoSender
                        // uses the highest data index as a completion marker.
                        let position = round - (8-count)
                        if position < 0 { continue }
                        let index = first + position
                        let offset = index * chunk
                        let len = min(chunk,data.count-offset)
                        let piece = UnsafeRawBufferPointer(rebasing:raw[offset..<(offset+len)])
                        if count > 1 {
                            let start = lane * chunk
                            for word in 0..<(len/8) {
                                parity[start/8+word] ^= piece.loadUnaligned(fromByteOffset:word*8,as:UInt64.self)
                            }
                            if len%8 != 0 {
                                parity.withUnsafeMutableBytes { p in
                                    for i in (len/8)*8..<len { p[start+i] ^= piece[i] }
                                }
                            }
                        }
                        if !make(index,false,piece) { return false }
                    }
                }
                for lane in 0..<lanes {
                    let first = base + lane*8
                    if first+1 >= parts { break }
                    let start = lane*chunk
                    let sent = parity.withUnsafeBytes {
                        make(first,true,UnsafeRawBufferPointer(rebasing:$0[start..<(start+chunk)]))
                    }
                    if !sent { return false }
                }
                base += lanes*8
            }
            return true
        }
    }
}
