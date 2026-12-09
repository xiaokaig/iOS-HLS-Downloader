import Foundation

/// H.264 Annex B 工具：拆 NAL、取 SPS/PPS、解析画面尺寸。
enum H264Tools {
    struct SPSInfo {
        let width: Int
        let height: Int
    }

    /// 把一段 Annex B 数据拆成 NAL（不含 00 00 01 起始码）。
    static func splitNALUnits(_ data: Data) -> [[UInt8]] {
        var units: [[UInt8]] = []
        let bytes = [UInt8](data)
        var index = 0
        var currentStart = -1
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                if currentStart >= 0 {
                    var end = index
                    // 4 字节起始码前面的 0 不算 NAL 内容。
                    while end > currentStart, bytes[end - 1] == 0 { end -= 1 }
                    if end > currentStart { units.append(Array(bytes[currentStart..<end])) }
                }
                index += 3
                currentStart = index
            } else {
                index += 1
            }
        }
        if currentStart >= 0, currentStart < bytes.count {
            var end = bytes.count
            while end > currentStart, bytes[end - 1] == 0 { end -= 1 }
            if end > currentStart { units.append(Array(bytes[currentStart..<end])) }
        }
        return units
    }

    /// 把 NAL 拼成 AVCC（每段前置 4 字节大端长度），AVAssetWriter 只吃这个。
    static func makeAVCC(from units: [[UInt8]]) -> Data {
        var out = Data(capacity: units.reduce(0) { $0 + $1.count + 4 })
        for unit in units {
            let length = unit.count
            out.append(UInt8((length >> 24) & 0xFF))
            out.append(UInt8((length >> 16) & 0xFF))
            out.append(UInt8((length >> 8) & 0xFF))
            out.append(UInt8(length & 0xFF))
            out.append(contentsOf: unit)
        }
        return out
    }

    /// 解析 SPS 拿到显示尺寸（考虑 crop，就是真机看到的大小）。
    static func parseSPS(_ nal: [UInt8]) -> SPSInfo? {
        guard nal.count > 4 else { return nil }
        var reader = BitReader(bytes: Array(nal.dropFirst()))
        guard let profile = reader.read(8),
              reader.read(8) != nil,
              reader.read(8) != nil,
              reader.readUE() != nil else { return nil }

        var chromaFormat = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = reader.readUE() else { return nil }
            chromaFormat = chroma
            if chroma == 3 { _ = reader.read(1) }
            guard reader.readUE() != nil, reader.readUE() != nil else { return nil }
            _ = reader.read(1)
            if reader.read(1) == 1 {
                let count = chroma != 3 ? 8 : 12
                for i in 0..<count {
                    if reader.read(1) == 1 {
                        skipScalingList(&reader, size: i < 6 ? 16 : 64)
                    }
                }
            }
        }

        guard reader.readUE() != nil else { return nil }          // log2_max_frame_num_minus4
        guard let pocType = reader.readUE() else { return nil }
        if pocType == 0 {
            guard reader.readUE() != nil else { return nil }
        } else if pocType == 1 {
            _ = reader.read(1)
            guard reader.readSE() != nil, reader.readSE() != nil, let count = reader.readUE() else { return nil }
            for _ in 0..<count { _ = reader.readSE() }
        }
        guard reader.readUE() != nil else { return nil }           // max_num_ref_frames
        _ = reader.read(1)                                         // gaps_in_frame_num
        guard let widthMbs = reader.readUE(),
              let heightMapUnits = reader.readUE(),
              let frameMbsOnly = reader.read(1) else { return nil }
        if frameMbsOnly == 0 { _ = reader.read(1) }
        _ = reader.read(1)                                         // direct_8x8_inference

        var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
        if reader.read(1) == 1 {
            guard let l = reader.readUE(), let r = reader.readUE(),
                  let t = reader.readUE(), let b = reader.readUE() else { return nil }
            cropLeft = l; cropRight = r; cropTop = t; cropBottom = b
        }

        let subWidth = (chromaFormat == 1 || chromaFormat == 2) ? 2 : 1
        let subHeight = chromaFormat == 1 ? 2 : 1
        let frameHeightMbs = (2 - frameMbsOnly) * (heightMapUnits + 1)
        let width = (widthMbs + 1) * 16 - (cropLeft + cropRight) * subWidth
        let height = frameHeightMbs * 16 - (cropTop + cropBottom) * subHeight * (2 - frameMbsOnly)
        guard width > 0, height > 0 else { return nil }
        return SPSInfo(width: width, height: height)
    }

    private static func skipScalingList(_ reader: inout BitReader, size: Int) {
        var lastScale = 8
        var nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 {
                guard let delta = reader.readSE() else { return }
                nextScale = (lastScale + delta + 256) % 256
            }
            if nextScale != 0 { lastScale = nextScale }
        }
    }
}

struct BitReader {
    private let bytes: [UInt8]
    private var bitPosition = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func read(_ count: Int) -> Int? {
        guard count > 0, count <= 32 else { return nil }
        var value = 0
        for _ in 0..<count {
            let byteIndex = bitPosition / 8
            guard byteIndex < bytes.count else { return nil }
            let shift = 7 - (bitPosition % 8)
            let bit = (bytes[byteIndex] >> shift) & 1
            value = (value << 1) | Int(bit)
            bitPosition += 1
        }
        return value
    }

    mutating func readUE() -> Int? {
        var leadingZeros = 0
        while true {
            guard let bit = read(1) else { return nil }
            if bit == 1 { break }
            leadingZeros += 1
            if leadingZeros > 31 { return nil }
        }
        if leadingZeros == 0 { return 0 }
        guard let rest = read(leadingZeros) else { return nil }
        return (1 << leadingZeros) - 1 + rest
    }

    mutating func readSE() -> Int? {
        guard let code = readUE() else { return nil }
        if code % 2 == 0 { return -code / 2 }
        return (code + 1) / 2
    }
}
