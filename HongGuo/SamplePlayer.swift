import Foundation
import SwiftUI
import AVFoundation
import CoreMedia
import VideoToolbox
import UIKit

/// 按采样取密文、在 Swift 里解密、缓存明文。
///
/// 关键点是「批量」：一次 Range 请求覆盖一大段连续采样，
/// 解出来之后逐帧取用。逐帧发 HTTP 会把播放器拖死。
final class SampleSource {
    let info: StreamInit
    let track: StreamTrackInit
    let url: URL

    /// 采样序号 → 明文
    private var cache: [Int: Data] = [:]
    /// 原始偏移 → entries 下标（entries 是按文件位置排过序的）
    private let offsetToEntry: [Int: Int]
    private let lock = NSLock()
    private let session: URLSession
    private var inFlight = Set<Int>()

    init(info: StreamInit, track: StreamTrackInit, url: URL, delta: Int) {
        self.info = info
        self.track = track
        self.url = url
        var map: [Int: Int] = [:]
        map.reserveCapacity(track.count)
        for i in 0..<track.count {
            map[track.offsets[i]] = i
        }
        self.offsetToEntry = map
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: cfg)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    /// 同步闭包里加锁，避开 async 上下文直接调 lock() 的告警
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// 某个采样（时间序）在原始文件里的起止
    func range(of sample: Int, plainOffsets: [Int], sizes: [Int], delta: Int) -> (start: Int, end: Int)? {
        guard sample >= 0, sample < plainOffsets.count, sample < sizes.count else { return nil }
        let start = plainOffsets[sample] + delta
        return (start, start + sizes[sample])
    }

    func cached(_ sample: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return cache[sample]
    }

    func store(_ sample: Int, _ plain: Data) {
        lock.lock()
        cache[sample] = plain
        lock.unlock()
    }

    /// 一次取一段：从 from 到 to（时间序，含两端）的连续采样，
    /// 合并成一次 Range 请求，解密后放进缓存。
    /// 取数据或解密失败时把原因报出去。
    /// 没有这个，失败就是一张黑屏，外面完全无从判断卡在哪一步。
    var onError: ((String) -> Void)?

    func fetch(samples: Range<Int>, plainOffsets: [Int], sizes: [Int], delta: Int) async {
        let list = Array(samples).filter { $0 >= 0 && $0 < plainOffsets.count }
        guard let first = list.first, let last = list.last else { return }

        let missing: [Int] = locked {
            let m = list.filter { cache[$0] == nil && !inFlight.contains($0) }
            for x in m { inFlight.insert(x) }
            return m
        }
        guard !missing.isEmpty else { return }

        guard !info.keyBytes.isEmpty else {
            unlock(missing)
            onError?("解密密钥为空")
            return
        }

        let start = plainOffsets[first] + delta
        let end = plainOffsets[last] + delta + sizes[last]
        guard end > start else { return }

        var req = URLRequest(url: url)
        req.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
        req.timeoutInterval = 20

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode < 400, !data.isEmpty else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                unlock(missing)
                onError?("取数据 HTTP \(code)")
                return
            }
            // 服务器可能忽略 Range 直接回整包，要按实际起点对齐
            let actualStart: Int
            if http.statusCode == 206 {
                actualStart = start
            } else {
                actualStart = 0
            }

            var failed = 0
            for i in list {
                let off = plainOffsets[i] + delta
                let size = sizes[i]
                let begin = off - actualStart
                guard begin >= 0, begin + size <= data.count else {
                    failed += 1
                    continue
                }
                let cipher = data.subdata(in: begin..<(begin + size))
                let ivHex = track.iv(at: offsetToEntry[off] ?? -1)
                let counter: [UInt8]
                if let iv = ivHex {
                    counter = AESCTR.counter(from: iv)
                } else {
                    counter = AESCTR.counter(base: Array(hexBytes(track.baseIv)), index: i)
                }
                if let plain = AESCTR.decrypt(cipher, key: info.keyBytes, counter: counter) {
                    store(i, plain)
                } else {
                    failed += 1
                }
            }
            unlock(missing)
            if failed > 0 {
                onError?("解密失败 \(failed)/\(list.count) 帧（key \(info.keyBytes.count) 字节）")
            }
        } catch {
            unlock(missing)
            onError?("取数据失败：\(error.localizedDescription)")
        }
    }

    private func unlock(_ list: [Int]) {
        lock.lock()
        for i in list { inFlight.remove(i) }
        lock.unlock()
    }

    private func hexBytes(_ s: String) -> [UInt8] {
        let c = Array(s.utf8)
        guard c.count % 2 == 0 else { return [] }
        var out = [UInt8]()
        var i = 0
        while i + 1 < c.count {
            func nib(_ x: UInt8) -> UInt8? {
                switch x {
                case 0x30...0x39: return x - 0x30
                case 0x41...0x46: return x - 0x41 + 10
                case 0x61...0x66: return x - 0x61 + 10
                default: return nil
                }
            }
            guard let h = nib(c[i]), let l = nib(c[i + 1]) else { return [] }
            out.append((h << 4) | l)
            i += 2
        }
        return out
    }
}

/// 抖音式播放器：自己解封装、自己解密、自己硬解、自己同步。
///
/// 画面走 AVSampleBufferDisplayLayer，声音走 AVSampleBufferAudioRenderer，
/// 两者挂在同一个 AVSampleBufferRenderSynchronizer 上，时间轴天然对齐。
/// 没有 AVPlayer 的起播状态机，切过去就是喂帧。
@MainActor
final class SamplePlayer: ObservableObject {
    let layer = AVSampleBufferDisplayLayer()
    let audioRenderer = AVSampleBufferAudioRenderer()
    let synchronizer = AVSampleBufferRenderSynchronizer()

    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var failed: String?
    @Published var isPlaying = false
    @Published var buffered: Double = 0
    @Published private(set) var rate: Float = 1.0

    /// 每 200ms 回报一次进度，给进度保存和 Now Playing 用
    var onTick: ((Double, Double) -> Void)?
    /// 播到结尾回调一次，用于自动连播
    var onEnd: (() -> Void)?

    /// 已经有可播内容（索引建好了）
    var ready: Bool { videoTrack != nil }

    private var videoTrack: MP4TrackIndex?
    private var audioTrack: MP4TrackIndex?
    private var videoSource: SampleSource?
    private var audioSource: SampleSource?
    private var videoDesc: CMFormatDescription?
    private var audioDesc: CMFormatDescription?

    private var videoNext = 0
    private var audioNext = 0
    private var pumpTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var generation = 0
    /// 结尾回调只触发一次
    private var reachedEnd = false
    /// 已喂进图层最后一帧的显示时间
    private var lastPts: Double = 0

    /// 前瞻窗口：解到「当前位置 + 这个秒数」为止
    private let lookahead: Double = 2.5
    /// 每次批量取的采样数
    private let batch = 24

    init() {
        // 只让画面层自己按 PTS 走。
        // 不把 layer 挂到 synchronizer 上：synchronizer 会等*所有* renderer 都有数据
        // 才推进时间轴，音频只要一时半会儿取不到帧，视频就一帧都不显示，表现为纯黑屏。
        layer.videoGravity = .resizeAspect

        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self = self else { return }
                await MainActor.run { self.tick() }
            }
        }
    }

    deinit {
        pumpTask?.cancel()
        tickTask?.cancel()
    }

    private func tick() {
        if layer.status == .failed {
            // 解码器出错后必须 flush 才能继续收帧
            layer.flush()
            if failed == nil { failed = "解码器重置（\(layer.error?.localizedDescription ?? "未知"))" }
        }
        if duration > 1, position >= duration - 0.2, !reachedEnd {
            reachedEnd = true
            onEnd?()
        }
        onTick?(position, duration)
    }

    // MARK: - 装载

    func load(session: StreamSession, startAt: Double) {
        generation += 1
        let gen = generation
        pumpTask?.cancel()
        stopSources()

        failed = nil
        position = startAt
        lastPts = startAt
        reachedEnd = false
        videoNext = 0
        audioNext = 0
        layer.flush()
        audioRenderer.flush()

        guard let index = try? MP4Index.parse(session.info.plainHead) else {
            failed = "mp4 索引解析失败"
            return
        }
        guard let v = index.video else {
            failed = "没有视频轨"
            return
        }
        videoTrack = v
        audioTrack = index.audio
        duration = Double(v.dts.last ?? 0) / Double(v.timescale)
        if let a = index.audio, (a.dts.last ?? 0) > 0 {
            duration = max(duration, Double(a.dts.last ?? 0) / Double(a.timescale))
        }

        videoDesc = v.makeFormatDescription()
        guard videoDesc != nil else {
            failed = "视频参数集解析失败"
            return
        }
        // 取数据出错要立刻反映到界面上，否则只剩一张黑屏
        let makeSource = { [weak self] (t: StreamTrackInit) -> SampleSource in
            let s = SampleSource(info: session.info, track: t, url: session.sourceURL, delta: session.info.delta)
            s.onError = { [weak self] msg in
                Task { @MainActor in
                    guard let self = self else { return }
                    if self.failed == nil { self.failed = msg }
                }
            }
            return s
        }
        if let info = session.info.video {
            videoSource = makeSource(info)
        } else {
            failed = "缺少视频采样表"
            return
        }

        // 从最近的同步帧开始解，否则前面几帧解不出来
        videoNext = previousSync(at: sampleIndex(at: startAt, track: v), track: v)
        isPlaying = true
        layer.requestMediaDataIfNecessary()
        startPump(gen: gen, startAt: startAt)
    }

    func play() {
        guard !isPlaying else { return }
        isPlaying = true
        layer.requestMediaDataIfNecessary()
    }

    func pause() {
        isPlaying = false
        layer.stopRequestingMediaData()
    }

    func seek(to seconds: Double) {
        guard let v = videoTrack else { return }
        let upper = duration > 0 ? duration : seconds
        let s = max(0, min(upper, seconds))
        position = s
        lastPts = s
        reachedEnd = false
        layer.flush()
        videoNext = previousSync(at: sampleIndex(at: s, track: v), track: v)
        if isPlaying { layer.requestMediaDataIfNecessary() }
    }

    func stop() {
        generation += 1
        pumpTask?.cancel()
        layer.flush()
        layer.stopRequestingMediaData()
        audioRenderer.flush()
        stopSources()
        isPlaying = false
    }

    // MARK: - 给播放页用的外壳接口

    func teardown() { stop() }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    func skip(_ seconds: Double) {
        seek(to: max(0, min(duration, position + seconds)))
    }

    func setRate(_ r: Float) {
        // 画面层没挂同步器，速率暂时不生效：先保证能出画面，
        // 变速等画面稳定后再接（届时改用 synchronizer 驱动并补齐音频）
        rate = r
    }

    private func stopSources() {
        videoSource?.invalidate()
        audioSource?.invalidate()
        videoSource = nil
        audioSource = nil
    }

    // MARK: - 索引换算

    private func sampleIndex(at seconds: Double, track: MP4TrackIndex) -> Int {
        let target = Int64(seconds * Double(track.timescale))
        var lo = 0, hi = track.dts.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if track.dts[mid] < target { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo)
    }

    private func previousSync(at index: Int, track: MP4TrackIndex) -> Int {
        var i = min(index, track.count - 1)
        while i > 0 && !track.isSync[i] { i -= 1 }
        return max(0, i)
    }

    // MARK: - 喂帧

    private func startPump(gen: Int, startAt: Double) {
        pumpTask = Task { [weak self] in
            guard let self = self else { return }
            while !Task.isCancelled {
                let moved = await MainActor.run { self.pumpOnce(gen: gen) }
                if moved { continue }
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
        }
    }

    /// 喂一批。返回是否真的喂了东西（决定要不要马上再喂一轮）。
    ///
    /// 不做时间窗前瞻：图层自己的缓冲上限就是最好的窗口。
    /// 只要 isReadyForMoreMediaData 为真就继续喂，塞满了自然停下来。
    private func pumpOnce(gen: Int) -> Bool {
        guard gen == generation else { return false }
        guard isPlaying else { return false }
        guard let v = videoTrack, let vDesc = videoDesc else { return false }
        guard let source = videoSource else { return false }

        let delta = source.info.delta
        var fed = false

        // ---- 视频 ----
        while videoNext < v.count {
            if !layer.isReadyForMoreMediaData { break }
            if let plain = source.cached(videoNext) {
                enqueueVideo(plain, index: videoNext, desc: vDesc, track: v)
                lastPts = Double(v.pts[videoNext]) / Double(v.timescale)
                position = lastPts
                videoNext += 1
                fed = true
            } else {
                let from = videoNext
                let to = min(v.count, videoNext + batch)
                Task {
                    await source.fetch(
                        samples: from..<to,
                        plainOffsets: v.offsets,   // 明文坐标，fetch 内部再加 delta
                        sizes: v.sizes,
                        delta: delta
                    )
                }
                break
            }
        }

        buffered = Double(videoNext) / Double(max(1, v.count)) * duration
        return fed
    }

    private func enqueueVideo(_ plain: Data, index: Int, desc: CMFormatDescription, track: MP4TrackIndex) {
        guard let sample = makeSample(
            plain, desc: desc,
            pts: track.pts[index], duration: Int64(track.durations[index]),
            dts: track.dts[index], timescale: track.timescale,
            isSync: track.isSync[index]
        ) else { return }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
    }

    private func enqueueAudio(_ plain: Data, index: Int, desc: CMFormatDescription, track: MP4TrackIndex) {
        guard let sample = makeSample(
            plain, desc: desc,
            pts: track.pts[index], duration: Int64(track.durations[index]),
            dts: track.dts[index], timescale: track.timescale,
            isSync: true
        ) else { return }
        if audioRenderer.status == .failed { audioRenderer.flush() }
        audioRenderer.enqueue(sample)
    }

    /// 一段明文（AVCC，带 4 字节长度前缀）打包成 CMSampleBuffer
    private func makeSample(
        _ data: Data, desc: CMFormatDescription,
        pts: Int64, duration: Int64, dts: Int64, timescale: Int32, isSync: Bool
    ) -> CMSampleBuffer? {
        guard !data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block = block else { return nil }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: block,
                offsetIntoDestination: 0, dataLength: data.count
            )
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: duration, timescale: timescale),
            presentationTimeStamp: CMTime(value: pts, timescale: timescale),
            decodeTimeStamp: CMTime(value: dts, timescale: timescale)
        )
        var size = data.count
        var sample: CMSampleBuffer?
        let made = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard made == noErr, let sample = sample else { return nil }

        if let attach = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attach) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attach, 0), to: CFMutableDictionary.self)
            let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
            if isSync {
                CFDictionaryRemoveValue(dict, key)
            } else {
                CFDictionarySetValue(dict, key, Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}

/// 把 AVSampleBufferDisplayLayer 塞进 SwiftUI
struct SampleVideoSurface: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    /// 画面层必须跟着宿主视图的尺寸走。
    /// 只在 updateUIView 里设 frame 是不够的：那时视图往往还是 zero 尺寸，
    /// 之后布局变化不会再回调，layer 就永远是 0×0 —— 表现为有声无画的黑屏。
    final class HostView: UIView {
        let videoLayer: AVSampleBufferDisplayLayer

        init(videoLayer: AVSampleBufferDisplayLayer) {
            self.videoLayer = videoLayer
            super.init(frame: .zero)
            backgroundColor = .black
            self.layer.addSublayer(videoLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> HostView {
        layer.videoGravity = .resizeAspect
        return HostView(videoLayer: layer)
    }

    func updateUIView(_ uiView: HostView, context: Context) {
        if uiView.videoLayer.frame != uiView.bounds {
            uiView.setNeedsLayout()
        }
    }
}
