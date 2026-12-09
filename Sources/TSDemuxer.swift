import Foundation

/// 一帧原始 ES 数据（还没转成 NAL / AAC 帧）。
struct TSElementaryFrame {
    enum Kind {
        case video
        case audio
    }

    let kind: Kind
    let pts: Int64
    let dts: Int64?
    let payload: Data
}

struct TSDemuxStats {
    var packets = 0
    var videoFrames = 0
    var audioFrames = 0
    var truncatedPES = 0
    var continuityJumps = 0
}

enum TSDemuxError: LocalizedError {
    case notTransportStream
    case readFailed(String)
    case noVideoStream
    case unsupportedVideoCodec(UInt8)
    case unsupportedAudioCodec(UInt8)
    case noSamples
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .notTransportStream: return "文件不是 188 字节对齐的 MPEG-TS"
        case .readFailed(let detail): return "读取源文件失败：\(detail)"
        case .noVideoStream: return "TS 里没有找到视频流（PAT/PMT 缺失或节目里没有 H.264）"
        case .unsupportedVideoCodec(let type): return "不支持的视频编码 stream_type=0x\(String(type, radix: 16))"
        case .unsupportedAudioCodec(let type): return "不支持的音频编码 stream_type=0x\(String(type, radix: 16))"
        case .noSamples: return "解复用没有产出任何样本"
        case .writerFailed(let detail): return "写 MP4 失败：\(detail)"
        }
    }
}

/// 纯 Swift 的 MPEG-TS 解复用：PAT/PMT 找流，PES 重组，输出 ES 帧。
/// 不依赖 AVFoundation —— 它只认 HLS 上下文里的 TS，直接读本地 .ts 会报 -11828。
final class TSDemuxer {
    private let url: URL

    private(set) var videoPID: UInt16?
    private(set) var audioPID: UInt16?
    private(set) var videoStreamType: UInt8 = 0
    private(set) var audioStreamType: UInt8 = 0

    private var pmtPID: UInt16?
    private var pmtParsed = false
    private var psiBuffers: [UInt16: Data] = [:]
    private var pesBuffers: [UInt16: Data] = [:]
    private var continuity: [UInt16: UInt8] = [:]
    private(set) var stats = TSDemuxStats()

    /// 每解出一帧调用一次；在后台线程同步回调，回调里要快。
    var onFrame: ((TSElementaryFrame) -> Void)?

    init(url: URL) {
        self.url = url
    }

    func demux() throws -> TSDemuxStats {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw TSDemuxError.readFailed("打不开文件")
        }
        defer { try? handle.close() }

        // 开头校验：188 整除 + 首字节 0x47。
        let head = try? handle.read(upToCount: 188 * 3)
        guard let head, head.count >= 188, head[head.startIndex] == 0x47 else {
            throw TSDemuxError.notTransportStream
        }
        try? handle.seek(toOffset: 0)

        var carry = Data()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 188 * 4096) ?? Data()
            } catch {
                throw TSDemuxError.readFailed(error.localizedDescription)
            }
            if chunk.isEmpty { break }
            carry.append(chunk)

            var consumed = 0
            carry.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                while consumed + 188 <= raw.count {
                    processPacket(base, consumed)
                    consumed += 188
                }
            }
            if consumed > 0 { carry.removeFirst(consumed) }
        }

        for pid in Array(pesBuffers.keys) { flushPES(pid) }
        guard videoPID != nil else { throw TSDemuxError.noVideoStream }
        return stats
    }

    // MARK: - TS 包

    private func processPacket(_ base: UnsafePointer<UInt8>, _ offset: Int) {
        guard base[offset] == 0x47 else { return }
        stats.packets += 1

        let pid = UInt16(base[offset + 1] & 0x1F) << 8 | UInt16(base[offset + 2])
        let payloadUnitStart = (base[offset + 1] & 0x40) != 0
        let adaptationControl = (base[offset + 3] >> 4) & 0x03
        let counter = base[offset + 3] & 0x0F

        if adaptationControl == 0 || adaptationControl == 2 { return }

        var payloadStart = offset + 4
        if adaptationControl == 3 {
            let adaptationLength = Int(base[offset + 4])
            payloadStart = offset + 5 + adaptationLength
            guard payloadStart < offset + 188 else { return }
        }
        let payloadLength = offset + 188 - payloadStart
        guard payloadLength > 0 else { return }

        // 连续计数器跳变说明丢包：这一帧大概率不完整，直接丢掉缓冲里的残片。
        if adaptationControl == 1 || adaptationControl == 3 {
            if let previous = continuity[pid] {
                let expected = (previous &+ 1) & 0x0F
                if counter != expected && counter != previous {
                    stats.continuityJumps += 1
                    if pesBuffers[pid] != nil { pesBuffers[pid] = nil }
                }
            }
            continuity[pid] = counter
        }

        if pid == 0 || pid == pmtPID {
            handlePSI(pid: pid, startIndicator: payloadUnitStart, base: base, from: payloadStart, length: payloadLength)
            return
        }

        guard pid == videoPID || pid == audioPID else { return }

        if payloadUnitStart {
            flushPES(pid)
        }
        guard pesBuffers[pid] != nil || payloadUnitStart else { return }
        pesBuffers[pid, default: Data()].append(contentsOf: UnsafeBufferPointer(start: base + payloadStart, count: payloadLength))
    }

    // MARK: - PSI（PAT / PMT）

    private func handlePSI(pid: UInt16, startIndicator: Bool, base: UnsafePointer<UInt8>, from start: Int, length: Int) {
        var cursor = start
        if startIndicator {
            let pointer = Int(base[start])
            cursor = start + 1 + pointer
            psiBuffers[pid] = Data()
        }
        let end = start + length
        guard cursor < end else { return }

        var buffer = psiBuffers[pid] ?? Data()
        buffer.append(contentsOf: UnsafeBufferPointer(start: base + cursor, count: end - cursor))

        while buffer.count >= 3 {
            let sectionLength = (Int(buffer[buffer.startIndex + 1] & 0x0F) << 8) | Int(buffer[buffer.startIndex + 2])
            let total = 3 + sectionLength
            if buffer.count < total { break }
            let section = Data(buffer.prefix(total))
            parseSection(pid: pid, section: section)
            buffer.removeFirst(total)
        }
        psiBuffers[pid] = buffer
    }

    private func parseSection(pid: UInt16, section: Data) {
        guard let tableID = section.first else { return }
        let bytes = [UInt8](section)

        if tableID == 0x00, pid == 0 {
            // PAT：找节目号对应的 PMT PID。
            guard bytes.count >= 12 else { return }
            var index = 8
            let end = bytes.count - 4
            while index + 4 <= end {
                let program = UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
                let mapPID = UInt16(bytes[index + 2] & 0x1F) << 8 | UInt16(bytes[index + 3])
                if program != 0 {
                    pmtPID = mapPID
                }
                index += 4
            }
            return
        }

        if tableID == 0x02, pid == pmtPID {
            guard bytes.count >= 16 else { return }
            let programInfoLength = (Int(bytes[10] & 0x0F) << 8) | Int(bytes[11])
            var index = 12 + programInfoLength
            let end = bytes.count - 4
            var foundVideo: UInt16?
            var foundVideoType: UInt8 = 0
            var foundAudio: UInt16?
            var foundAudioType: UInt8 = 0
            while index + 5 <= end {
                let streamType = bytes[index]
                let elementaryPID = UInt16(bytes[index + 1] & 0x1F) << 8 | UInt16(bytes[index + 2])
                let esInfoLength = (Int(bytes[index + 3] & 0x0F) << 8) | Int(bytes[index + 4])
                switch streamType {
                case 0x1B, 0x24:
                    if foundVideo == nil { foundVideo = elementaryPID; foundVideoType = streamType }
                case 0x0F, 0x11, 0x03, 0x04:
                    if foundAudio == nil { foundAudio = elementaryPID; foundAudioType = streamType }
                default:
                    break
                }
                index += 5 + esInfoLength
            }
            videoPID = foundVideo
            videoStreamType = foundVideoType
            audioPID = foundAudio
            audioStreamType = foundAudioType
            pmtParsed = true
        }
    }

    // MARK: - PES

    private func flushPES(_ pid: UInt16) {
        guard let data = pesBuffers.removeValue(forKey: pid), data.count >= 9 else { return }
        let bytes = [UInt8](data.prefix(19))
        guard bytes[0] == 0, bytes[1] == 0, bytes[2] == 1 else { return }

        let streamID = bytes[3]
        let declaredLength = Int(bytes[4]) << 8 | Int(bytes[5])
        if declaredLength > 0, data.count < declaredLength + 6 {
            stats.truncatedPES += 1
            return
        }

        let flags2 = bytes.count > 7 ? bytes[7] : 0
        let headerLength = bytes.count > 8 ? Int(bytes[8]) : 0
        let payloadStart = 9 + headerLength
        guard payloadStart < data.count else { return }

        var pts: Int64 = -1
        var dts: Int64?
        let startIndex = data.startIndex
        if flags2 & 0x80 != 0, data.count >= 14 {
            pts = Self.readTimestamp(data, startIndex + 9)
        }
        if flags2 & 0x40 != 0, data.count >= 19 {
            dts = Self.readTimestamp(data, startIndex + 14)
        }

        // 没有 PTS 的帧没法定位，直接丢。
        guard pts >= 0 else { return }

        let payload = data.subdata(in: (startIndex + payloadStart)..<data.endIndex)
        guard !payload.isEmpty else { return }

        let kind: TSElementaryFrame.Kind = streamID >= 0xE0 ? .video : .audio
        if kind == .video { stats.videoFrames += 1 } else { stats.audioFrames += 1 }
        onFrame?(TSElementaryFrame(kind: kind, pts: pts, dts: dts, payload: payload))
    }

    private static func readTimestamp(_ data: Data, _ offset: Int) -> Int64 {
        let b0 = Int64(data[offset] & 0x0E)
        let b1 = Int64(data[offset + 1])
        let b2 = Int64(data[offset + 2] & 0xFE)
        let b3 = Int64(data[offset + 3])
        let b4 = Int64(data[offset + 4] & 0xFE)
        return (b0 << 29) | (b1 << 22) | (b2 << 14) | (b3 << 7) | (b4 >> 1)
    }
}
