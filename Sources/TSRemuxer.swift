import AVFoundation
import CoreMedia
import Foundation

/// 自己解 TS、自己喂 AVAssetWriter：不解码、不重编码，直接搬 H.264 和 AAC。
/// AVFoundation 只认 HLS 上下文里的 TS，读本地 .ts 会报 -11828，所以这一步必须自己做。
final class TSRemuxer {
    struct Result {
        var width: Int
        var height: Int
        var videoFrames: Int
        var audioFrames: Int
        var droppedFrames: Int
        var duration: Double
    }

    private let source: URL
    private let destination: URL

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    /// 失败时把走过的阶段一起带出去，省得只能翻日志。
    private var trace: [String] = []

    func run(progress: ((Double) -> Void)? = nil) throws -> Result {
        trace.removeAll()
        do {
            return try execute(progress: progress)
        } catch {
            let ns = error as NSError
            let prefix = trace.isEmpty ? "" : "[\(trace.joined(separator: " · "))] "
            throw NSError(domain: "TSRemuxer", code: ns.code, userInfo: [
                NSLocalizedDescriptionKey: prefix + ns.localizedDescription
            ])
        }
    }

    private func execute(progress: ((Double) -> Void)? = nil) throws -> Result {
        let probe = makeDemuxer()
        var candidates: [String: (count: Int, sps: [UInt8], pps: [UInt8])] = [:]
        var audioConfig: AudioConfig?
        var totalBytes: Int64 = 1
        if let values = try? source.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize {
            totalBytes = Int64(max(size, 1))
        }
        var scanned: Int64 = 0
        // 尺寸按「帧数」统计，不看 SPS 出现次数：有些源只在片子开头插一次 SPS。
        var currentSizeKey: String?
        var lastPPS: [UInt8]?
        // 尺寸切换的时间点；pass 1 结束后据此推出「广告段」在源时间轴上的区间。
        var sizeEvents: [(pts: Int64, key: String)] = []

        probe.onFrame = { frame in
            scanned += Int64(frame.payload.count)
            if let progress { progress(min(0.15, Double(scanned) / Double(totalBytes) * 0.15)) }
            switch frame.kind {
            case .video:
                let units = H264Tools.splitNALUnits(frame.payload)
                var sps: [UInt8]?
                var pps: [UInt8]?
                for unit in units {
                    guard let header = unit.first else { continue }
                    switch header & 0x1F {
                    case 7: if sps == nil { sps = unit }
                    case 8: if pps == nil { pps = unit }
                    default: break
                    }
                }
                if let pps, lastPPS == nil { lastPPS = pps }
                if let sps, let info = H264Tools.parseSPS(sps) {
                    let key = "\(info.width)x\(info.height)"
                    currentSizeKey = key
                    var entry = candidates[key] ?? (count: 0, sps: sps, pps: pps ?? lastPPS ?? [])
                    entry.sps = sps
                    if let pps { entry.pps = pps }
                    candidates[key] = entry
                }
                if let key = currentSizeKey, var entry = candidates[key] {
                    entry.count += 1
                    candidates[key] = entry
                    if sizeEvents.last?.key != key { sizeEvents.append((frame.pts, key)) }
                }
            case .audio:
                if audioConfig == nil, !frame.payload.isEmpty {
                    audioConfig = AudioConfig(firstFrame: frame.payload)
                }
            }
        }
        do {
            _ = try probe.demux()
        } catch {
            let videoPIDText = probe.videoPID.map { String($0, radix: 16) } ?? "nil"
            trace.append("第一遍扫描失败(包 \(probe.stats.packets)，视频PID \(videoPIDText))")
            throw error
        }
        let videoPIDText = probe.videoPID.map { String($0, radix: 16) } ?? "nil"
        let audioPIDText = probe.audioPID.map { String($0, radix: 16) } ?? "nil"
        trace.append("扫描 包\(probe.stats.packets) v\(videoPIDText) a\(audioPIDText) 帧\(probe.stats.videoFrames)/\(probe.stats.audioFrames)")

        let candidateText = candidates.map { "\($0.key)×\($0.value.count)" }.joined(separator: ",")
        trace.append("候选[\(candidateText)] 音频\(audioConfig == nil ? "nil" : "有")")
        guard let chosen = candidates.max(by: { $0.value.count < $1.value.count }) else {
            throw TSDemuxError.noSamples
        }
        let targetWidth = Int(chosen.key.split(separator: "x").first ?? "0") ?? 0
        let targetHeight = Int(chosen.key.split(separator: "x").last ?? "0") ?? 0
        guard targetWidth > 0, targetHeight > 0 else { throw TSDemuxError.noSamples }

        // 广告段（分辨率与主片不同）在源时间轴上的区间，视频和音频都按它跳过，
        // 跳过的长度会从输出时间轴里扣掉，成品不会留一段黑场。
        let targetKey = chosen.key
        var plannedSkips: [(start: Int64, end: Int64)] = []
        var openSkipStart: Int64?
        for event in sizeEvents {
            if event.key != targetKey {
                if openSkipStart == nil { openSkipStart = event.pts }
            } else if let start = openSkipStart {
                plannedSkips.append((start, event.pts))
                openSkipStart = nil
            }
        }
        if let start = openSkipStart {
            plannedSkips.append((start, Int64.max / 4))
        }

        guard let videoFormat = Self.makeVideoFormat(sps: chosen.value.sps, pps: chosen.value.pps) else {
            throw TSDemuxError.writerFailed("无法用 SPS/PPS 建立 H.264 格式描述")
        }
        let audioFormat = audioConfig.flatMap { Self.makeAudioFormat($0) }
        if audioConfig != nil, audioFormat == nil { trace.append("音频格式描述创建失败") }
        if let audioFormat, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat) {
            trace.append("音频格式 \(Int(asbd.pointee.mSampleRate))Hz \(asbd.pointee.mChannelsPerFrame)ch")
        }

        try? FileManager.default.removeItem(at: destination)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw TSDemuxError.writerFailed(error.localizedDescription)
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        // 379 能写完 9274 帧，380 加上 mediaTimeScale=90000 之后 49 帧就永久不 ready，
        // writer 状态还停在 writing、也不给 error。这行先撤掉，时间戳仍是 90kHz，
        // 由 writer 自己换算。
        // 非实时模式下 writer 会做精细交错，同步 append 等到缓冲区满就永久卡住；
        // 写本地文件不需要交错调度，交给 finishWriting 收尾即可。
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw TSDemuxError.writerFailed("写入器不接受该 H.264 参数集（\(targetWidth)x\(targetHeight)，SPS \(chosen.value.sps.count)B / PPS \(chosen.value.pps.count)B）")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audioFormat {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            } else {
                trace.append("AudioInput 被拒(\(audioConfig?.sampleRate ?? 0)Hz/\(audioConfig?.channels ?? 0)ch)")
            }
        }

        guard writer.startWriting() else {
            throw TSDemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting 失败")
        }
        writer.startSession(atSourceTime: .zero)
        trace.append("writer启动 \(targetWidth)x\(targetHeight) 跳过\(plannedSkips.count)段")

        // 输出时间轴用 DTS 增量累加重建：源 DTS 本身单调，跨分片/跨广告段的巨大跳变
        // 按上一帧实际间隔补齐。这样不依赖 pts/dts 同一口径的区间比较，也不会把
        // 广告段时长带进成品。AVAssetWriter 对 PTS 倒退不宽容，显示时间做单调兜底。
        var lastRawDTS: Int64 = -1
        var outputDTS: Int64 = 0
        var lastGap: Int64 = 3600          // 上一帧的实际间隔，跨段时按它补齐
        let maxAcceptableGap: Int64 = 9000  // 超过 0.1s 视为跨段
        var ptsOrigin: Int64 = -1
        var skippedTicks: Int64 = 0
        var lastTimings: [String] = []
        var dtsFallbacks = 0
        var idrWaits = 0
        var videoStarted = false
        var videoFrames = 0
        var audioFrames = 0
        var dropped = 0
        var lastWrittenPTS: Int64 = 0
        var firstWriteError: Error?
        var audioBase: CMTime?
        var emittedAudioFrames: Int64 = 0
        let sampleRate = audioConfig?.sampleRate ?? 44100

        func fallsInSkippedRange(_ pts: Int64) -> Bool {
            for range in plannedSkips where pts >= range.start && pts < range.end { return true }
            return false
        }

        func flush(_ input: AVAssetWriterInput, _ buffer: CMSampleBuffer) -> Bool {
            var guardCount = 0
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    trace.append("flush 停 status=\(writer.status.rawValue) v\(videoFrames) a\(audioFrames)")
                    return false
                }
                // 非实时模式下 writer 的封装队列要靠 runloop 推进，
                // 纯 usleep 空转会让它永远不 ready。
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
                guardCount += 1
                if guardCount == 2500 {
                    trace.append("flush 5秒不ready v\(videoFrames) a\(audioFrames) status=\(writer.status.rawValue)")
                }
                if guardCount > 5000 {
                    trace.append("flush 10秒超时 v\(videoFrames) a\(audioFrames) status=\(writer.status.rawValue)")
                    return false
                }
            }
            let accepted = input.append(buffer)
            if !accepted {
                trace.append("append 被拒 v\(videoFrames) a\(audioFrames) err=\(writer.error?.localizedDescription ?? "nil")")
            }
            return accepted
        }

        let passTwo = makeDemuxer()
        var processedPES: Int64 = 0
        passTwo.onFrame = { frame in
            guard firstWriteError == nil else { return }
            processedPES += 1
            if processedPES % 200 == 0, let progress {
                progress(min(0.99, 0.15 + Double(scanned + processedPES * 20000) / Double(totalBytes) * 0.8))
            }

            switch frame.kind {
            case .video:
                let units = H264Tools.splitNALUnits(frame.payload)
                var frameDimensions: (Int, Int)?
                for unit in units {
                    guard let header = unit.first, (header & 0x1F) == 7 else { continue }
                    if let info = H264Tools.parseSPS(unit) {
                        frameDimensions = (info.width, info.height)
                    }
                }

                // 广告段分辨率不同：混进来容器会按第一段定型，整片被拉成宽条。
                // 主尺寸之外的一律丢，时间轴按 plannedSkips 扣掉那一段。
                if let dims = frameDimensions, dims.0 != targetWidth || dims.1 != targetHeight {
                    dropped += 1
                    return
                }
                if fallsInSkippedRange(frame.pts) {
                    dropped += 1
                    return
                }

                let isVideoIDR = units.contains { unit in
                    guard let header = unit.first else { return false }
                    return (header & 0x1F) == 5
                }
                // 第一帧必须是 IDR，否则 writer 会直接拒收整条轨。
                if !videoStarted {
                    if !isVideoIDR {
                        dropped += 1
                        idrWaits += 1
                        return
                    }
                    videoStarted = true
                }

                let payloadUnits = units.filter {
                    guard let header = $0.first else { return false }
                    let type = header & 0x1F
                    return type != 7 && type != 8
                }
                guard !payloadUnits.isEmpty else { return }
                let avcc = H264Tools.makeAVCC(from: payloadUnits)

                // 解码时间轴走 DTS：解复用输出本身就是 DTS 递增的，这里只兜底
                // 缺失 DTS 的帧和极小回退，绝不拿 PTS 去「修正」解码顺序。
                // 有些帧的 PES 头只带 PTS 不带 DTS（B 帧流里很常见，约占两成），
                // 用上一帧 DTS 加实际间隔推一个，不能丢。
                var rawDTS = frame.dts ?? -1
                if rawDTS < 0 {
                    rawDTS = lastRawDTS >= 0 ? lastRawDTS + lastGap : frame.pts
                    dtsFallbacks += 1
                }
                if lastRawDTS >= 0 {
                    let gap = rawDTS - lastRawDTS
                    if gap > 0 && gap <= maxAcceptableGap {
                        outputDTS += gap
                        lastGap = gap
                    } else if gap > maxAcceptableGap {
                        // 分片/广告段边界：跳过量记下来，显示时间要跟着扣掉，
                        // 否则 PTS 还停在原来的大时间轴上，和压缩后的 DTS 对不上。
                        skippedTicks += gap - lastGap
                        outputDTS += lastGap
                    } else {
                        // DTS 重复或倒退：至少推进 1 tick，否则 writer 会收到相同时间戳。
                        outputDTS += 1
                    }
                }
                lastRawDTS = rawDTS
                if ptsOrigin < 0 { ptsOrigin = rawDTS }

                let decode = outputDTS
                // 显示时间直接用源 PTS 减基准，B 帧乱序原样保留——MP4 的 ctts 就是干这个的。
                // 之前用 decode + (pts - dts) 推，遇到无 DTS 的帧会塌成一片，
                // 再被 +1 兜底压实，四帧挤在同一 tick，writer 直接罢工。
                var presentation = frame.pts - ptsOrigin - skippedTicks
                if presentation < decode { presentation = decode }

                guard let buffer = Self.makeVideoSample(avcc: avcc, format: videoFormat, pts: presentation, dts: decode, duration: lastGap, isSync: isVideoIDR) else {
                    dropped += 1
                    return
                }
                if lastTimings.count >= 6 { lastTimings.removeFirst() }
                lastTimings.append("\(decode)/\(presentation)/\(lastGap)")
                guard flush(videoInput, buffer) else {
                    firstWriteError = TSDemuxError.writerFailed(writer.error?.localizedDescription ?? "写入视频样本失败")
                    return
                }
                videoFrames += 1
                lastWrittenPTS = max(lastWrittenPTS, presentation)

            case .audio:
                guard let audioInput, let audioFormat else { return }
                if fallsInSkippedRange(frame.pts) {
                    dropped += 1
                    return
                }
                let bytes = [UInt8](frame.payload)
                var index = 0
                if audioBase == nil {
                    audioBase = CMTime(value: outputDTS, timescale: 90000)
                }
                while index + 7 <= bytes.count {
                    guard bytes[index] == 0xFF, (bytes[index + 1] & 0xF0) == 0xF0 else {
                        index += 1
                        continue
                    }
                    let protectionAbsent = bytes[index + 1] & 0x01
                    let frameLength = (Int(bytes[index + 3] & 0x03) << 11)
                        | (Int(bytes[index + 4]) << 3)
                        | (Int(bytes[index + 5] & 0xE0) >> 5)
                    let headerLength = protectionAbsent == 1 ? 7 : 9
                    guard frameLength >= headerLength, index + frameLength <= bytes.count else { break }
                    let raw = Data(bytes[(index + headerLength)..<(index + frameLength)])
                    index += frameLength
                    if raw.isEmpty { continue }

                    let stamp = CMTimeAdd(
                        audioBase ?? .zero,
                        CMTime(value: CMTimeValue(emittedAudioFrames) * 1024, timescale: CMTimeScale(sampleRate))
                    )
                    guard let buffer = Self.makeAudioSample(raw: raw, format: audioFormat, pts: stamp, sampleRate: sampleRate) else { continue }
                    guard flush(audioInput, buffer) else {
                        firstWriteError = TSDemuxError.writerFailed(writer.error?.localizedDescription ?? "写入音频样本失败")
                        return
                    }
                    audioFrames += 1
                    emittedAudioFrames += 1
                }
            }
        }
        do {
            _ = try passTwo.demux()
        } catch {
            trace.append("第二遍失败 已写v\(videoFrames)/a\(audioFrames)")
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        trace.append("第二遍完成 v\(videoFrames) a\(audioFrames) drop\(dropped) dtsFallback\(dtsFallbacks) idrWait\(idrWaits)")

        videoInput.markAsFinished()
        audioInput?.markAsFinished()

        if let firstWriteError {
            trace.append("写入中断 v\(videoFrames)/a\(audioFrames) drop\(dropped) pts\(lastWrittenPTS) 时序[\(lastTimings.joined(separator: " "))]")
            writer.cancelWriting()
            // 诊断版：产物留着，方便拿真实文件分析，不再静默删掉。
            let stamp = Int(Date().timeIntervalSince1970)
            let kept = destination.deletingLastPathComponent()
                .appendingPathComponent("remux-failed-\(stamp).mp4")
            if (try? FileManager.default.copyItem(at: destination, to: kept)) != nil {
                let size = (try? FileManager.default.attributesOfItem(atPath: kept.path)[.size] as? Int) ?? 0
                trace.append("失败产物 \(kept.lastPathComponent) \(size)B")
            } else {
                let exists = FileManager.default.fileExists(atPath: destination.path)
                trace.append("产物保留失败 \(destination.lastPathComponent) 存在=\(exists)")
            }
            throw firstWriteError
        }

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()

        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw TSDemuxError.writerFailed("finish status=\(writer.status.rawValue) 已写v\(videoFrames)/a\(audioFrames)：" + (writer.error?.localizedDescription ?? "无 error"))
        }
        guard videoFrames > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw TSDemuxError.noSamples
        }

        // writer 说完成不代表文件可读：先自己摸一遍轨道，别让坏文件流到外层
        // 只留一个 -11821。这里用同步 API，避免在非隔离上下文里起 Task。
        let checkAsset = AVURLAsset(url: destination)
        let checkTracks = checkAsset.tracks
        let checkVideoCount = checkTracks.filter { $0.mediaType == .video }.count
        let checkAudioCount = checkTracks.filter { $0.mediaType == .audio }.count
        let checkSeconds = CMTimeGetSeconds(checkAsset.duration)
        guard checkVideoCount > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw TSDemuxError.writerFailed("写出后文件读不出视频轨（v\(videoFrames)/a\(audioFrames)，文件 \(((try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.intValue ?? 0) B）")
        }
        trace.append("自检 v\(checkVideoCount) a\(checkAudioCount) 时长\(String(format: "%.1f", checkSeconds.isFinite ? checkSeconds : -1))秒")
        progress?(1)

        let duration = Double(lastWrittenPTS) / 90000.0
        return Result(
            width: targetWidth,
            height: targetHeight,
            videoFrames: videoFrames,
            audioFrames: audioFrames,
            droppedFrames: dropped,
            duration: duration
        )
    }

    private func makeDemuxer() -> TSDemuxer {
        TSDemuxer(url: source)
    }

    // MARK: - 格式描述

    private static func makeVideoFormat(sps: [UInt8], pps: [UInt8]) -> CMFormatDescription? {
        var format: CMFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsBuffer -> OSStatus in
            guard let spsBase = spsBuffer.baseAddress else { return -1 }
            return pps.withUnsafeBufferPointer { ppsBuffer -> OSStatus in
                guard let ppsBase = ppsBuffer.baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointerBuffer in
                    sizes.withUnsafeBufferPointer { sizeBuffer in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pointerBuffer.baseAddress!,
                            parameterSetSizes: sizeBuffer.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &format
                        )
                    }
                }
            }
        }
        return status == noErr ? format : nil
    }

    private static func makeAudioFormat(_ config: AudioConfig) -> CMFormatDescription? {
        var streamDescription = AudioStreamBasicDescription(
            mSampleRate: Double(config.sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(config.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var cookie = config.audioSpecificConfig
        var format: CMFormatDescription?
        let status = cookie.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &streamDescription,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: raw.count,
                magicCookie: base,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        return status == noErr ? format : nil
    }

    private static func makeVideoSample(avcc: Data, format: CMFormatDescription, pts: Int64, dts: Int64, duration: Int64, isSync: Bool) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let created = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard created == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copied = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: max(1, duration), timescale: 90000),
            presentationTimeStamp: CMTime(value: pts, timescale: 90000),
            decodeTimeStamp: CMTime(value: dts, timescale: 90000)
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }
        // passthrough 写 H.264 必须标出非关键帧：不标的话 stss 会把每帧都当 IDR，
        // 解码器读到 P/B 帧报 -11821，writer 也会卡在依赖校验上。
        if !isSync,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let first = CFArrayGetValueAtIndex(attachments, 0) {
            let dict = unsafeBitCast(first, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    private static func makeAudioSample(raw: Data, format: CMFormatDescription, pts: CMTime, sampleRate: Int) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let created = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: raw.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: raw.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard created == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copied = raw.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: raw.count
            )
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1024, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var size = raw.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        )
        return status == noErr ? sampleBuffer : nil
    }

    /// ADTS 头里抠出 AAC 配置，audio 轨靠它建格式描述。
    struct AudioConfig {
        var objectType: Int = 2
        var sampleRateIndex: Int = 4
        var channels: Int = 2
        var sampleRate: Int = 44100

        /// 裸 ASC（2 字节），给需要 AudioSpecificConfig 本身的地方用。
        var rawAudioSpecificConfig: Data {
            let byte0 = UInt8((objectType << 3) | (sampleRateIndex >> 1))
            let byte1 = UInt8(((sampleRateIndex & 0x01) << 7) | (channels << 3))
            return Data([byte0, byte1])
        }

        /// passthrough 写入时 writer 会自己补 4 字节 version+flags，再把 cookie 原样接上
        /// （386 实测：给 2 字节 ASC，esds 出来是 6 字节 = 4 + 2）。
        /// 只给裸 ASC 时 esds 里没有 DecoderSpecificInfo，AVFoundation 判定音频不可解码，
        /// 表现就是有画面完全没声，只有第三方播放器容错才出声。
        /// 这里给去掉 version 的完整描述符链，整体正好拼成标准 esds。
        var audioSpecificConfig: Data {
            let asc = [UInt8](rawAudioSpecificConfig)
            let dsi: [UInt8] = [0x05, UInt8(asc.count)] + asc
            // 04: DecoderConfigDescriptor，内容 = 13 字节固定项 + DecoderSpecificInfo
            let dcd: [UInt8] = [0x04, UInt8(13 + dsi.count),
                                0x40,                                   // objectTypeIndication: MPEG-4 Audio
                                0x15,                                   // streamType: audio
                                0x00, 0x00, 0x00,                       // bufferSizeDB
                                0x00, 0x02, 0x02, 0xC1,                 // maxBitrate
                                0x00, 0x01, 0xF7, 0xBD] + dsi           // avgBitrate
            let sl: [UInt8] = [0x06, 0x01, 0x02]                    // SLConfigDescriptor
            let es: [UInt8] = [0x03, UInt8(3 + dcd.count + sl.count),
                               0x00, 0x01,                          // ES_ID
                               0x00] + dcd + sl                      // flags
            return Data(es)                                            // version+flags 由 writer 补
        }

        init?(firstFrame: Data) {
            let bytes = [UInt8](firstFrame.prefix(9))
            guard bytes.count >= 7, bytes[0] == 0xFF, (bytes[1] & 0xF0) == 0xF0 else { return nil }
            objectType = Int((bytes[2] >> 6) & 0x03) + 1
            sampleRateIndex = Int((bytes[2] >> 2) & 0x0F)
            channels = Int(((bytes[2] & 0x01) << 2) | ((bytes[3] >> 6) & 0x03))
            let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            sampleRate = sampleRateIndex < rates.count ? rates[sampleRateIndex] : 44100
            if channels == 0 { channels = 2 }
        }
    }
}
