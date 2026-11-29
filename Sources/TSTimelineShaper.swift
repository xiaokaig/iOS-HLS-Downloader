import Foundation

/// 这些站点的分段常常带着「源站剪掉内容后留下的 PTS 大洞」：
/// 广告块在 0–15 秒，正文第一片却从 81 秒开始，中间空了 66 秒。
/// VLC 的 mp4 muxer 遇到这种洞会写出「容器 189 秒、视频只有 82 秒」的坏索引，
/// 导出的 MP4 一拖就跳、时长也不对。
///
/// 拼 TS 的时候就逐片对齐到「按 EXTINF 累加的时间轴」，把洞抹平：
/// 每片只在首尾 PTS 对不上（>0.75 秒）时整体平移 PTS/DTS/PCR，片内音画关系不动。
final class TSTimelineShaper {
    private static let packetSize = 188
    private static let wrap: Int64 = 1 << 33
    private static let tolerance: Double = 0.75

    private(set) var shiftedSegments = 0
    private(set) var lastShiftSeconds: Double = 0
    private var expectedStart: Double?

    /// 返回本次平移了多少秒（0 表示这段本来就是连续的）。
    func shape(_ data: inout Data, duration: Double) -> Double {
        guard let first = Self.firstPresentationTime(in: data) else {
            expectedStart = (expectedStart ?? 0) + duration
            return 0
        }
        let firstSeconds = Double(first) / 90_000
        var deltaTicks: Int64 = 0
        if let expectedStart {
            let diff = expectedStart - firstSeconds
            if abs(diff) > Self.tolerance {
                deltaTicks = Int64((diff * 90_000).rounded())
            }
        }
        if deltaTicks != 0 {
            Self.shift(&data, delta: deltaTicks)
            shiftedSegments += 1
            lastShiftSeconds = Double(deltaTicks) / 90_000
        }
        expectedStart = firstSeconds + Double(deltaTicks) / 90_000 + duration
        return Double(deltaTicks) / 90_000
    }

    // MARK: - TS 读写

    private static func firstPresentationTime(in data: Data) -> Int64? {
        var result: Int64?
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count / packetSize
            for index in 0..<count {
                if let pts = presentationTime(base + index * packetSize) {
                    result = pts
                    return
                }
            }
        }
        return result
    }

    private static func presentationTime(_ packet: UnsafePointer<UInt8>) -> Int64? {
        guard packet[0] == 0x47 else { return nil }
        guard (packet[1] & 0x40) != 0 else { return nil }
        let adaptationControl = (packet[3] >> 4) & 0x03
        guard adaptationControl & 0x01 != 0 else { return nil }
        var offset = 4
        if adaptationControl & 0x02 != 0 { offset += 1 + Int(packet[4]) }
        guard offset + 14 <= packetSize,
              packet[offset] == 0x00, packet[offset + 1] == 0x00, packet[offset + 2] == 0x01 else { return nil }
        guard packet[offset + 7] & 0x80 != 0 else { return nil }
        return readTimestamp(packet + offset + 9)
    }

    private static func readTimestamp(_ bytes: UnsafePointer<UInt8>) -> Int64 {
        (Int64((bytes[0] >> 1) & 0x07) << 30)
            | (Int64(bytes[1]) << 22)
            | (Int64((bytes[2] >> 1) & 0x7F) << 15)
            | (Int64(bytes[3]) << 7)
            | Int64((bytes[4] >> 1) & 0x7F)
    }

    private static func writeTimestamp(_ bytes: UnsafeMutablePointer<UInt8>, _ value: Int64) {
        bytes[0] = (bytes[0] & 0xF0) | UInt8(((value >> 30) & 0x07) << 1) | 0x01
        bytes[1] = UInt8((value >> 22) & 0xFF)
        bytes[2] = UInt8(((value >> 15) & 0x7F) << 1) | 0x01
        bytes[3] = UInt8((value >> 7) & 0xFF)
        bytes[4] = UInt8((value & 0x7F) << 1) | 0x01
    }

    private static func wrapAdd(_ value: Int64, _ delta: Int64) -> Int64 {
        let sum = (value + delta) % wrap
        return sum < 0 ? sum + wrap : sum
    }

    private static func shift(_ data: inout Data, delta: Int64) {
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count / packetSize
            for index in 0..<count {
                let packet = base + index * packetSize
                guard packet[0] == 0x47 else { continue }
                let adaptationControl = (packet[3] >> 4) & 0x03
                var offset = 4
                if adaptationControl & 0x02 != 0 {
                    let adaptationLength = Int(packet[4])
                    if adaptationLength >= 7, (packet[5] & 0x10) != 0 {
                        let programClock = (Int64(packet[6]) << 25)
                            | (Int64(packet[7]) << 17)
                            | (Int64(packet[8]) << 9)
                            | (Int64(packet[9]) << 1)
                            | Int64((packet[10] >> 7) & 0x01)
                        let shifted = wrapAdd(programClock, delta)
                        packet[6] = UInt8((shifted >> 25) & 0xFF)
                        packet[7] = UInt8((shifted >> 17) & 0xFF)
                        packet[8] = UInt8((shifted >> 9) & 0xFF)
                        packet[9] = UInt8((shifted >> 1) & 0xFF)
                        packet[10] = (packet[10] & 0x7F) | UInt8((shifted & 0x01) << 7)
                    }
                    offset += 1 + adaptationLength
                }
                guard (packet[1] & 0x40) != 0, adaptationControl & 0x01 != 0,
                      offset + 14 <= packetSize,
                      packet[offset] == 0x00, packet[offset + 1] == 0x00, packet[offset + 2] == 0x01 else {
                    continue
                }
                let flags = packet[offset + 7]
                if flags & 0x80 != 0 {
                    let target = packet + offset + 9
                    writeTimestamp(target, wrapAdd(readTimestamp(target), delta))
                }
                if flags & 0x40 != 0 {
                    let target = packet + offset + 14
                    writeTimestamp(target, wrapAdd(readTimestamp(target), delta))
                }
            }
        }
    }
}
