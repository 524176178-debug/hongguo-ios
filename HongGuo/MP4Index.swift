// v0.6.4a · VisualSampleEntry 子盒子起点修正为 +86；hvcC 只取 VPS/SPS/PPS
import Foundation
import AudioToolbox
import CoreMedia
import VideoToolbox

/// 一条轨的完整索引：采样位置、大小、时间戳、关键帧标记、解码参数集。
///
/// 这里的 offset 都是「明文坐标」（plainHead 里的 stco 已经被 patchChunkOffsets
/// 调整过），要取密文时再加上 StreamInit.delta 就是原始文件坐标。
struct MP4TrackIndex {
    var trackId: Int
    let isVideo: Bool
    let timescale: Int32
    var width: Int
    var height: Int

    /// avcC 的 NAL 参数集（SPS/PPS）或 hvcC 的三组（VPS/SPS/PPS）
    var parameterSets: [[UInt8]] = []
    var isHEVC = false
    var nalHeaderLength: Int32 = 4

    /// mp4a 的 AudioSpecificConfig
    var audioConfig: [UInt8] = []
    /// 完整的 esds 载荷（version/flags + 0x03 ES_Descriptor 整段）。
    /// Apple 文档对 MPEG-4 AAC 的 magicCookie 要求是「the ESDS」，
    /// 只传最里层那 2~4 字节 ASC，渲染器对不上 ASBD，直接进 .failed。
    var esdsCookie: [UInt8] = []
    var sampleRate: Int = 44100
    var channels: Int = 2
    /// 音频格式描述创建失败时的 OSStatus，用来定位「有画面没声音」到底断在哪
    var formatStatus: OSStatus = noErr

    var offsets: [Int] = []
    var sizes: [Int] = []
    var dts: [Int64] = []
    var pts: [Int64] = []
    var durations: [Int32] = []
    var isSync: [Bool] = []

    var count: Int { offsets.count }

    /// 建 CMFormatDescription，喂给解码器用。失败返回 nil。
    ///
    /// 参数集指针必须在同一个 withUnsafeBufferPointer 里构造并传递：
    /// 一旦把 baseAddress 存到闭包外面再用，那块内存可能已经失效。
    /// 从 AudioSpecificConfig 的头 5 位读出 audioObjectType，映射成 CoreAudio 的 formatID。
    /// 5 = SBR（HE-AAC），29 = PS（HE-AACv2），核心采样率只有输出的一半，
    /// 用 AAC-LC 的 formatID 解出来是静音。
    private func audioFormatID() -> AudioFormatID {
        guard let first = audioConfig.first else { return kAudioFormatMPEG4AAC }
        let aot = Int(first >> 3)
        switch aot {
        case 5: return kAudioFormatMPEG4AAC_HE
        case 29: return kAudioFormatMPEG4AAC_HE_V2
        default: return kAudioFormatMPEG4AAC
        }
    }

    mutating func makeFormatDescription() -> CMFormatDescription? {
        if isVideo {
            guard !parameterSets.isEmpty else { return nil }

            // 先把所有参数集拼成一段连续内存，再按偏移取指针
            var flat: [UInt8] = []
            var lens: [Int] = []
            var offsets: [Int] = []
            for s in parameterSets {
                offsets.append(flat.count)
                lens.append(s.count)
                flat.append(contentsOf: s)
            }

            var desc: CMFormatDescription?
            let status = flat.withUnsafeBufferPointer { buf -> OSStatus in
                guard let base = buf.baseAddress else { return OSStatus(-1) }
                var ptrs: [UnsafePointer<UInt8>] = offsets.map { base + $0 }
                return ptrs.withUnsafeMutableBufferPointer { pp -> OSStatus in
                    lens.withUnsafeMutableBufferPointer { ss -> OSStatus in
                        if isHEVC {
                            // HEVC 必须 VPS+SPS+PPS 齐全，少一个建不出解码器
                            guard pp.count >= 3 else { return OSStatus(-1) }
                            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: pp.count,
                                parameterSetPointers: pp.baseAddress!,
                                parameterSetSizes: ss.baseAddress!,
                                nalUnitHeaderLength: nalHeaderLength,
                                extensions: nil,
                                formatDescriptionOut: &desc
                            )
                        } else {
                            guard pp.count >= 2 else { return OSStatus(-1) }
                            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: pp.count,
                                parameterSetPointers: pp.baseAddress!,
                                parameterSetSizes: ss.baseAddress!,
                                nalUnitHeaderLength: nalHeaderLength,
                                formatDescriptionOut: &desc
                            )
                        }
                    }
                }
            }
            return status == noErr ? desc : nil
        } else {
            guard !audioConfig.isEmpty else { return nil }
            var asbd = AudioStreamBasicDescription()
            asbd.mSampleRate = Float64(sampleRate)
            // formatID 必须跟着 ASC 里的 audioObjectType 走。
            // 实测这批片源里两种都有：1210 = AAC-LC，eb8a0800 = HE-AACv2(PS)。
            // 统一按 kAudioFormatMPEG4AAC 声明，HE 那几条解码器建不出来，就没声音。
            asbd.mFormatID = audioFormatID()
            asbd.mFormatFlags = 0
            asbd.mBytesPerPacket = 0
            // 每包样本数不能硬写 1024。这批片源 HE-AACv2 的核心采样率 22050、
            // 输出 44100，一帧覆盖 2048 个输出样本，stts 里的 delta 也是 2048。
            // 按 1024 声明会和真实帧时长冲突，渲染器只肯播第一帧就 .failed
            // —— 表现就是「响了一声，然后再也没声」。
            asbd.mFramesPerPacket = UInt32(max(1, durations.first.map { Int($0) } ?? 1024))
            asbd.mBytesPerFrame = 0
            asbd.mChannelsPerFrame = UInt32(channels)
            asbd.mBitsPerChannel = 0
            asbd.mReserved = 0

            // 必须让 CoreAudio 把派生字段补全（mBytesPerPacket / mBytesPerFrame
            // / mBitsPerChannel 等）。全 0 的 ASBD 交给 CMAudioFormatDescriptionCreate
            // 会被判成不完整格式直接失败，返回 nil，于是音频轨被摘掉、全程静音。
            var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            AudioFormatGetProperty(
                kAudioFormatProperty_FormatInfo,
                0,
                nil,
                &asbdSize,
                &asbd
            )
            // FormatInfo 会按 formatID 重置每包样本数，这里再钉回真实值
            asbd.mFramesPerPacket = UInt32(max(1, durations.first.map { Int($0) } ?? 1024))

            // 这个函数名字带 CM 前缀，属于 CoreMedia；不带前缀的 AudioFormatDescriptionCreate 不存在
            // magicCookie 用 ASC（AudioSpecificConfig）。这是 Apple 对 AAC 的标准 cookie。
            // 用整段 esds 取代它会让解码器按错误的参数建起来，边播边解出噪声 ——
            // 用户听到的是「中间突然炸的一声」，而不是没声或正常音。
            let cookie = audioConfig.isEmpty ? esdsCookie : audioConfig
            var out: CMAudioFormatDescription?
            let status: OSStatus = withUnsafePointer(to: &asbd) { asbdPtr in
                cookie.withUnsafeBufferPointer { cfg -> OSStatus in
                    CMAudioFormatDescriptionCreate(
                        allocator: kCFAllocatorDefault,
                        asbd: asbdPtr,
                        layoutSize: 0,
                        layout: nil,
                        magicCookieSize: cfg.count,
                        magicCookie: cfg.baseAddress.map { UnsafeRawPointer($0) },
                        extensions: nil,
                        formatDescriptionOut: &out
                    )
                }
            }
            formatStatus = status
            guard status == noErr, let made = out else { return nil }
            return made
        }
    }
}

/// 从 plainHead 里把 moov 拆开，得到视频轨和音频轨的完整索引。
struct MP4Index {
    var video: MP4TrackIndex?
    var audio: MP4TrackIndex?

    // MARK: - 盒子遍历

    private struct Box {
        let type: String
        let start: Int      // 载荷起点
        let end: Int        // 盒子末尾
    }

    private static func boxes(_ data: Data, _ from: Int, _ to: Int) -> [Box] {
        var out: [Box] = []
        var p = from
        while p + 8 <= to {
            let size32 = Int(data.be32(p))
            let type = data.typeString(p + 4)
            var header = 8
            var size = size32
            if size32 == 1 {
                guard p + 16 <= to else { break }
                size = Int(data.be64(p + 8))
                header = 16
            } else if size32 == 0 {
                size = to - p
            }
            if size < header || p + size > to { break }
            out.append(Box(type: type, start: p + header, end: p + size))
            p += size
        }
        return out
    }

    private static func child(_ data: Data, _ parent: Box, _ type: String) -> Box? {
        boxes(data, parent.start, parent.end).first { $0.type == type }
    }

    private static func children(_ data: Data, _ parent: Box, _ type: String) -> [Box] {
        boxes(data, parent.start, parent.end).filter { $0.type == type }
    }

    // MARK: - 解析入口

    static func parse(_ plainHead: Data) throws -> MP4Index {
        var result = MP4Index()
        let top = boxes(plainHead, 0, plainHead.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else {
            throw MP4IndexError.badBox("没有 moov")
        }
        for trak in children(plainHead, moov, "trak") {
            guard let mdia = child(plainHead, trak, "mdia"),
                  let hdlr = child(plainHead, mdia, "hdlr"),
                  let minf = child(plainHead, mdia, "minf"),
                  let stbl = child(plainHead, minf, "stbl")
            else { continue }

            let handler = plainHead.typeString(hdlr.start + 8)
            let isVideo = handler == "vide"
            let isAudio = handler == "soun"
            guard isVideo || isAudio else { continue }

            // mdhd 载荷：version/flags(4) creation(4) modification(4) timescale(4)
            var timescale: Int32 = 90000
            if let mdhd = child(plainHead, mdia, "mdhd") {
                var base = mdhd.start + 4
                let version = plainHead.byte(mdhd.start)
                if version == 1 { base += 16 } else { base += 8 }
                let ts = Int32(bitPattern: plainHead.be32(base))
                if ts > 0 { timescale = ts }
            }

            var track = MP4TrackIndex(
                trackId: 0, isVideo: isVideo, timescale: timescale,
                width: 0, height: 0
            )
            // tkhd 载荷里 trackID 在 version/flags(4) + creation(4) + modification(4) 之后
            if let tkhd = child(plainHead, trak, "tkhd") {
                var base = tkhd.start + 4
                let version = plainHead.byte(tkhd.start)
                if version == 1 { base += 16 } else { base += 8 }
                track.trackId = Int(plainHead.be32(base))
            }

            try readSampleTable(plainHead, stbl, into: &track)

            if isVideo {
                if result.video == nil { result.video = track }
            } else {
                if result.audio == nil { result.audio = track }
            }
        }
        guard result.video != nil || result.audio != nil else {
            throw MP4IndexError.noTrack
        }
        return result
    }

    // MARK: - stbl

    private static func readSampleTable(_ data: Data, _ stbl: Box, into track: inout MP4TrackIndex) throws {
        // ---- stsd：解码参数 ----
        if let stsd = child(data, stbl, "stsd") {
            readSampleDescription(data, stsd, into: &track)
        }

        // ---- stsz：每个采样大小 ----
        if let stsz = child(data, stbl, "stsz") {
            let constant = Int(data.be32(stsz.start + 4))
            let count = Int(data.be32(stsz.start + 8))
            if constant != 0 {
                track.sizes = Array(repeating: constant, count: count)
            } else {
                var sizes: [Int] = []
                sizes.reserveCapacity(count)
                var p = stsz.start + 12
                for _ in 0..<count {
                    guard p + 4 <= stsz.end else { break }
                    sizes.append(Int(data.be32(p)))
                    p += 4
                }
                track.sizes = sizes
            }
        }

        // ---- stsc + stco/co64：每个采样的文件偏移 ----
        var chunkOffsets: [Int] = []
        if let stco = child(data, stbl, "stco") {
            let n = Int(data.be32(stco.start + 4))
            var p = stco.start + 8
            for _ in 0..<n {
                guard p + 4 <= stco.end else { break }
                chunkOffsets.append(Int(data.be32(p)))
                p += 4
            }
        } else if let co64 = child(data, stbl, "co64") {
            let n = Int(data.be32(co64.start + 4))
            var p = co64.start + 8
            for _ in 0..<n {
                guard p + 8 <= co64.end else { break }
                chunkOffsets.append(Int(data.be64(p)))
                p += 8
            }
        }

        if let stsc = child(data, stbl, "stsc"), !chunkOffsets.isEmpty {
            let n = Int(data.be32(stsc.start + 4))
            var entries: [(first: Int, per: Int)] = []
            var p = stsc.start + 8
            for _ in 0..<n {
                guard p + 12 <= stsc.end else { break }
                let first = Int(data.be32(p))
                let per = Int(data.be32(p + 4))
                entries.append((first, per))
                p += 12
            }

            var offsets: [Int] = []
            offsets.reserveCapacity(track.sizes.count)
            var sampleIndex = 0
            for (i, base) in chunkOffsets.enumerated() {
                let chunkNo = i + 1
                var per = entries.first?.per ?? 1
                for e in entries where e.first <= chunkNo { per = e.per }
                var cursor = base
                for _ in 0..<per {
                    guard sampleIndex < track.sizes.count else { break }
                    offsets.append(cursor)
                    cursor += track.sizes[sampleIndex]
                    sampleIndex += 1
                }
                if sampleIndex >= track.sizes.count { break }
            }
            track.offsets = offsets
        }

        // ---- stts：DTS 与每帧时长 ----
        if let stts = child(data, stbl, "stts") {
            let n = Int(data.be32(stts.start + 4))
            var p = stts.start + 8
            var dts: [Int64] = []
            var durations: [Int32] = []
            var clock: Int64 = 0
            for _ in 0..<n {
                guard p + 8 <= stts.end else { break }
                let count = Int(data.be32(p))
                let delta = Int32(bitPattern: data.be32(p + 4))
                for _ in 0..<count {
                    dts.append(clock)
                    durations.append(delta)
                    clock += Int64(delta)
                }
                p += 8
            }
            track.dts = dts
            track.durations = durations
        }

        // ---- ctts：PTS = DTS + 偏移（有 B 帧时才有）----
        track.pts = track.dts
        if let ctts = child(data, stbl, "ctts") {
            let n = Int(data.be32(ctts.start + 4))
            var p = ctts.start + 8
            var pts = track.dts
            var idx = 0
            for _ in 0..<n {
                guard p + 8 <= ctts.end else { break }
                let count = Int(data.be32(p))
                let offset = Int32(bitPattern: data.be32(p + 4))
                for _ in 0..<count {
                    if idx < pts.count {
                        pts[idx] = track.dts[idx] + Int64(offset)
                    }
                    idx += 1
                }
                p += 8
            }
            track.pts = pts
        }

        // ---- stss：关键帧编号（1 基）。没有这个盒子说明全是关键帧 ----
        if let stss = child(data, stbl, "stss") {
            let n = Int(data.be32(stss.start + 4))
            var flags = Array(repeating: false, count: track.count)
            var p = stss.start + 8
            for _ in 0..<n {
                guard p + 4 <= stss.end else { break }
                let no = Int(data.be32(p))
                if no >= 1 && no <= flags.count { flags[no - 1] = true }
                p += 4
            }
            track.isSync = flags
        } else {
            track.isSync = Array(repeating: true, count: track.count)
        }

        // ---- 统一截断：五个数组必须等长 ----
        // offsets 来自 stco+stsc，dts/durations/pts 来自 stts，isSync 来自 stss，
        // 各盒子展开后的条目数不一定相等（头部截断、畸形表都会造成偏差）。
        // 而 pumpOnce 按 offsets.count 循环、按 pts/dts 下标取值 ——
        // 一旦 pts 比 offsets 短，恢复观看时 videoNext 直接落在后段就数组越界，
        // Swift 越界是终止进程，try/catch 都拦不住 —— 这就是「继续观看闪退」。
        let unified = min(track.count, track.dts.count, track.durations.count, track.pts.count)
        if unified < track.count {
            track.offsets = Array(track.offsets[0..<unified])
            track.sizes = Array(track.sizes[0..<unified])
        }
        if unified < track.dts.count { track.dts = Array(track.dts[0..<unified]) }
        if unified < track.durations.count { track.durations = Array(track.durations[0..<unified]) }
        if unified < track.pts.count { track.pts = Array(track.pts[0..<unified]) }
        if unified < track.isSync.count { track.isSync = Array(track.isSync[0..<unified]) }
        // sizes 可能本来就比 offsets 短（stsz 少条目），同样截齐
        let finalCount = min(track.offsets.count, track.sizes.count)
        if finalCount < track.offsets.count {
            track.offsets = Array(track.offsets[0..<finalCount])
            if finalCount < track.dts.count { track.dts = Array(track.dts[0..<finalCount]) }
            if finalCount < track.durations.count { track.durations = Array(track.durations[0..<finalCount]) }
            if finalCount < track.pts.count { track.pts = Array(track.pts[0..<finalCount]) }
            if finalCount < track.isSync.count { track.isSync = Array(track.isSync[0..<finalCount]) }
        }
    }

    // MARK: - stsd

    private static func readSampleDescription(_ data: Data, _ stsd: Box, into track: inout MP4TrackIndex) {
        // stsd 载荷：[version/flags 4][entry_count 4][entry...]
        let entryStart = stsd.start + 8
        guard entryStart + 8 <= stsd.end else { return }
        let entrySize = Int(data.be32(entryStart))
        let entryEnd = min(entryStart + entrySize, stsd.end)
        let format = data.typeString(entryStart + 4)

        if track.isVideo {
            // VisualSampleEntry 布局（从 entry 的 size 字段算起）：
            //   size(4) type(4) reserved(6) data_reference_index(2)   -> 16
            //   pre_defined(2) reserved(2) pre_defined(12)            -> 32
            //   width(2)@32 height(2)@34                              -> 36
            //   horizresolution(4) vertresolution(4) reserved(4)
            //   frame_count(2) compressorname(32) depth(2) pre_defined(2)
            //   子盒子从 +86 开始，不是 +78：那 8 字节是 reserved(6)+dref(2)，
            //   从 78 开始会把 compressorname 当成 size 读，解出天文数字后直接 break，
            //   结果 parameterSets 永远是空数组，建解码器时抱参数错误。
            track.width = Int(data.be16(entryStart + 32))
            track.height = Int(data.be16(entryStart + 34))
            if let cfg = boxes(data, entryStart + 86, entryEnd).first(where: {
                $0.type == "avcC" || $0.type == "hvcC"
            }) {
                if cfg.type == "avcC" {
                    readAVCC(data, cfg, into: &track)
                } else {
                    readHVCC(data, cfg, into: &track)
                }
            }
        } else if format == "mp4a" {
            // AudioSampleEntry: 8(header) + 20 固定字段，子盒子从 +28 开始
            let channels = Int(data.be16(entryStart + 8 + 16))
            let rate = Int(data.be32(entryStart + 8 + 24)) >> 16
            track.channels = channels > 0 ? channels : 2
            track.sampleRate = rate > 0 ? rate : 44100
            if let esds = boxes(data, entryStart + 8 + 28, entryEnd).first(where: { $0.type == "esds" }) {
                readESDS(data, esds, into: &track)
            }
        }
    }

    /// avcC：version(1) profile(1) compat(1) level(1) lenSize(1) numSPS(1) ...
    private static func readAVCC(_ data: Data, _ box: Box, into track: inout MP4TrackIndex) {
        guard box.start + 6 <= box.end else { return }
        let lengthSize = Int32(data.byte(box.start + 4) & 0x03) + 1
        track.nalHeaderLength = lengthSize
        track.isHEVC = false

        var p = box.start + 5
        guard p < box.end else { return }
        let numSPS = Int(data.byte(p) & 0x1F)
        p += 1
        var sets: [[UInt8]] = []
        for _ in 0..<numSPS {
            guard p + 2 <= box.end else { break }
            let len = Int(data.be16(p))
            p += 2
            guard p + len <= box.end else { break }
            sets.append([UInt8](data[p..<(p + len)]))
            p += len
        }
        guard p < box.end else { return }
        let numPPS = Int(data.byte(p))
        p += 1
        for _ in 0..<numPPS {
            guard p + 2 <= box.end else { break }
            let len = Int(data.be16(p))
            p += 2
            guard p + len <= box.end else { break }
            sets.append([UInt8](data[p..<(p + len)]))
            p += len
        }
        track.parameterSets = sets
    }

    /// hvcC：结构与 avcC 不同，三组数组（VPS/SPS/PPS）
    ///
    /// 实测样本里 numArrays=4，除了 VPS(32)/SPS(33)/PPS(34) 还带一组 SEI(39)。
    /// CMVideoFormatDescriptionCreateFromHEVCParameterSets 只认前三种，
    /// 混进 SEI 会直接返回参数错误 —— 所以这里按类型过滤，并且固定 32/33/34 的顺序。
    private static func readHVCC(_ data: Data, _ box: Box, into track: inout MP4TrackIndex) {
        guard box.start + 23 <= box.end else { return }
        let lengthSize = Int32(data.byte(box.start + 21) & 0x03) + 1
        track.nalHeaderLength = lengthSize
        track.isHEVC = true

        var p = box.start + 22
        guard p < box.end else { return }
        let numArrays = Int(data.byte(p))
        p += 1

        var byType: [Int: [[UInt8]]] = [:]
        for _ in 0..<numArrays {
            guard p + 3 <= box.end else { break }
            // 数组头 3 字节：completeness/reserved/nal_unit_type(1) + numNalus(2)
            let nalType = Int(data.byte(p) & 0x3F)
            let numNalus = Int(data.be16(p + 1))
            p += 3
            for _ in 0..<numNalus {
                guard p + 2 <= box.end else { break }
                let len = Int(data.be16(p))
                p += 2
                guard p + len <= box.end else { break }
                if nalType == 32 || nalType == 33 || nalType == 34 {
                    byType[nalType, default: []].append([UInt8](data[p..<(p + len)]))
                }
                p += len
            }
        }

        var sets: [[UInt8]] = []
        for t in [32, 33, 34] {
            if let group = byType[t] { sets.append(contentsOf: group) }
        }
        track.parameterSets = sets
    }

    /// esds：描述符是**嵌套**的，路径固定为
    ///   0x03 ES_Descriptor → 0x04 DecoderConfigDescriptor → 0x05 DecoderSpecificInfo
    /// AudioSpecificConfig 在最里层。只在顶层扫 0x05 永远扫不到，
    /// audioConfig 一直是空的 —— 表现就是「有画面但一点声音都没有」。
    private static func readESDS(_ data: Data, _ box: Box, into track: inout MP4TrackIndex) {
        // 先原样留下整段 esds 载荷：它就是 magicCookie 要的东西
        if box.start < box.end {
            track.esdsCookie = [UInt8](data[box.start..<box.end])
        }
        var p = box.start + 4
        let end = box.end
        var depth = 0
        while p + 1 < end && depth < 8 {
            let tag = data.byte(p)
            p += 1
            // 描述符长度是 7 位一段，最多 4 段
            var len = 0
            for _ in 0..<4 {
                guard p < end else { return }
                let b = data.byte(p)
                p += 1
                len = (len << 7) | Int(b & 0x7F)
                if b & 0x80 == 0 { break }
            }
            guard len >= 0, p + len <= end else { return }

            switch tag {
            case 0x05:
                if len > 0 {
                    track.audioConfig = [UInt8](data[p..<(p + len)])
                    return
                }
            case 0x03:
                // ES_ID(2) + flags(1)；flags 高位可能再带 dependsOn / URL / OCR
                var skip = 3
                if skip <= len {
                    let flags = data.byte(p + 2)
                    if flags & 0x80 != 0 { skip += 2 }
                    if flags & 0x40 != 0 { skip += 1 + Int(data.byte(p + skip)) }
                    if flags & 0x20 != 0 { skip += 2 }
                }
                p += min(skip, len)
                depth += 1
                continue
            case 0x04:
                // objectType(1) + streamType(1) + bufferSize(3) + maxBitrate(4) + avgBitrate(4)
                p += min(13, len)
                depth += 1
                continue
            default:
                break
            }
            p += len
        }
    }
}

enum MP4IndexError: Error, LocalizedError {
    case badBox(String)
    case noTrack

    var errorDescription: String? {
        switch self {
        case .badBox(let s): return "mp4 结构异常：\(s)"
        case .noTrack: return "mp4 里没有可用的轨"
        }
    }
}

// MARK: - 读写小工具

extension Data {
    func byte(_ i: Int) -> UInt8 {
        guard i >= 0, i < count else { return 0 }
        return self[index(startIndex, offsetBy: i)]
    }

    func be16(_ i: Int) -> UInt16 {
        (UInt16(byte(i)) << 8) | UInt16(byte(i + 1))
    }

    func be32(_ i: Int) -> UInt32 {
        (UInt32(byte(i)) << 24) | (UInt32(byte(i + 1)) << 16)
            | (UInt32(byte(i + 2)) << 8) | UInt32(byte(i + 3))
    }

    func be64(_ i: Int) -> UInt64 {
        (UInt64(be32(i)) << 32) | UInt64(be32(i + 4))
    }

    func typeString(_ i: Int) -> String {
        guard i + 4 <= count else { return "" }
        var s = ""
        for k in 0..<4 {
            let c = byte(i + k)
            s.append(Character(UnicodeScalar(c)))
        }
        return s
    }
}

extension Int32 {
    /// mdhd 有时读不到，给个兜底
    func nonzeroOr(_ fallback: Int32) -> Int32 {
        self > 0 ? self : fallback
    }
}
