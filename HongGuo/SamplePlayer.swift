// v0.6.13b · 索引解析改走 @MainActor 方法回主线程（嵌套闭包解包 weak self 在 Swift 6 会报错）
import Foundation
import SwiftUI
import AVFoundation
import CoreMedia
import VideoToolbox
import UIKit

/// 崩溃路标：续播闪退一直没抓到现场，干脆在关键节点把进度写进 UserDefaults。
/// 闪退后重启 App，首页会显示上次停在哪一步，照着这个就能定位到具体函数。
enum DebugTrace {
    private static let key = "hgDebugStage"
    static func mark(_ stage: String) {
        UserDefaults.standard.set(stage, forKey: key)
    }
    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
    static func last() -> String? {
        UserDefaults.standard.string(forKey: key)
    }
}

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
    /// 连续失败次数：偶发一次网络抖动不该在界面上弹提示
    private var failureStreak = 0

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
        guard end > start else {
            unlock(missing)
            return
        }

        var req = URLRequest(url: url)
        req.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
        req.timeoutInterval = 15

        // 网络抖动重试两次：一次超时就弹提示，界面看起来像坏了
        for attempt in 1...3 {
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    unlock(missing)
                    return
                }
                guard http.statusCode < 400, !data.isEmpty else {
                    unlock(missing)
                    if http.statusCode == 416 {
                        // 请求区间越过了文件末尾：按已取完处理，避免无限重试同一段
                        for i in missing { store(i, Data()) }
                        onError?("取数据越界（HTTP 416），已跳过尾部")
                    } else {
                        failureStreak += 1
                        if failureStreak >= 2 { onError?("取数据 HTTP \(http.statusCode)") }
                    }
                    return
                }

                // 服务器可能忽略 Range 直接回整包，要按实际起点对齐
                let actualStart = http.statusCode == 206 ? start : 0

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
                    failureStreak += 1
                    if failureStreak >= 2 {
                        onError?("解密失败 \(failed)/\(list.count) 帧（key \(info.keyBytes.count) 字节）")
                    }
                } else {
                    failureStreak = 0
                }
                return
            } catch {
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 350_000_000)
                    continue
                }
                unlock(missing)
                failureStreak += 1
                if failureStreak >= 2 {
                    onError?("取数据失败：\(error.localizedDescription)")
                }
                return
            }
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
    /// 必须可替换：换集时 flush() 只是「请求清空」，队列里的旧帧可能还没丢干净，
    /// 这时喂进新一集的 sample（分辨率、参数集都可能不同）会让图层抛
    /// Objective-C 异常 —— Swift catch 不到，表现为点到某一集瞬间闪退。
    /// 换集就整个换一张新图层，队列天然是干净的。
    @Published private(set) var layer = AVSampleBufferDisplayLayer()
    /// 正在准备这一集（后台解析索引中）。
    /// duration 在解析完成前恒为 0，只靠 duration 判断「已加载」会失效：
    /// activate() 会被反复触发，每次都当没加载过再 load 一次，
    /// generation 一路递增，前面每一次解析结果都被自己丢掉 —— 结果就是永远黑屏。
    @Published private(set) var isLoading = false
    /// 音频为什么没接上。有画面却静音时，这一行直接指出断在哪一环。
    @Published private(set) var audioNote: String?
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
    /// audioRenderer 是否已经挂到 synchronizer 上
    private var audioAttached = false
    /// 挂上音频时的起始游标：用来判断「挂上了却一帧都没喂进去」
    private var audioStartIndex = 0
    /// 音频起播的最后期限。到点还没喂进任何帧就摘掉，退回纯视频
    private var audioDeadline = Date.distantPast
    /// 本次 load 的起始视频游标
    private var videoStartIndex = 0
    /// 时间轴是否已启动。synchronizer 会等所有挂着的 renderer 都有数据才推进，
    /// 所以必须等音视频各自喂进至少一帧再 setRate(1)，否则一开始就是黑屏等数据。
    private var timelineStarted = false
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
    /// 前后台通知的观察者
    private var observers: [NSObjectProtocol] = []
    /// 解码器连续自愈次数：成功出帧就归零，超过阈值才认定真的坏了
    private var recoverCount = 0
    /// 崩溃路标：首帧入队后把进度写成「已开始播放」
    private var firstEnqueued = false
    private var audioFirstMarked = false
    /// 进后台前是否正在播：回前台据此决定要不要自动继续
    private var wasPlayingBeforeBackground = false
    /// 上一次尝试自愈的时间，用来节流
    private var lastRecoverAt = Date.distantPast
    /// 音频会话只需要配置一次
    private static var audioSessionReady = false

    init() {
        layer.videoGravity = .resizeAspect

        // 音频会话必须配成 playback：否则侧边静音开关一拨就没声音，
        // 而且会被当成「提示音」，一响就把别的 App 的音频掐掉。
        // 这段以前只在废弃的 PlayerEngine 里，SamplePlayer 从来没配过。
        if !Self.audioSessionReady {
            Self.audioSessionReady = true
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
        }

        // 图层必须挂到 synchronizer 上，它才会按 PTS 定时出画。
        // 不挂的语义是「来一帧就显示一帧」，喂多快就播多快 ——
        // 表现是整集几秒钟放完，而且泵送全速会把连接池打满，连带取数据超时。
        synchronizer.addRenderer(layer)

        // 前后台切换必须管：iOS 在后台会回收硬件解码器，
        // 回前台时 layer.status 变成 .failed 而且 error 往往是 nil，
        // 不重建就只能显示「解码器重置（未知）」。进入后台时主动停住，
        // 省得解码器被系统抢走时还在往队列里塞帧。
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.wasPlayingBeforeBackground = self.isPlaying
                self.pause()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeAfterForeground() }
        })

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
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    /// 回前台：解码器多半已经被系统回收，重建后再接着放
    private func resumeAfterForeground() {
        guard videoTrack != nil else { return }
        if layer.status == .failed { recoverDecoder() }
        if wasPlayingBeforeBackground {
            wasPlayingBeforeBackground = false
            play()
        }
    }

    /// 解码器失效后的自愈：清空队列，并退到当前时间点之前的关键帧重喂。
    ///
    /// 只 flush 是没用的 —— 队列里的帧全丢了，而 videoNext 还停在原来的位置，
    /// 继续喂下去都是依赖前面帧的 P 帧，解不出来只会再一次 failed，死循环。
    /// 时间轴也要一起挪到那个关键帧，否则喂进去的帧 PTS 全落后，
    /// 会被 synchronizer 当成追赶帧立刻丢掉，画面依然不动。
    private func recoverDecoder() {
        layer.flush()
        guard let v = videoTrack else { return }
        let now = synchronizer.currentTime().seconds
        let anchored = (now.isFinite && now > 0) ? now : position
        videoNext = previousSync(at: sampleIndex(at: anchored, track: v), track: v)
        let keyPts = Double(v.pts[videoNext]) / Double(v.timescale)
        synchronizer.setRate(isPlaying ? rate : 0, time: CMTime(seconds: keyPts, preferredTimescale: 600))
        position = keyPts
    }

    /// 换一张干净的图层。
    ///
    /// flush() 只是把「请清空」排进队列，返回时队里可能还有旧帧；
    /// 紧接着喂新一集的 sample，格式一旦对不上，AVFoundation 会抛
    /// Objective-C 异常，Swift 无法捕获 —— 这就是换集闪退。
    /// 换新图层就没这个问题，旧图层连同它队里的东西一起被丢掉。
    private func rebuildLayer() {
        // removeRenderer 必须带时间点；这个重载是同步的，返回时旧图层已真正脱离时间轴
        synchronizer.removeRenderer(layer, at: .zero)
        layer.flush()
        let fresh = AVSampleBufferDisplayLayer()
        fresh.videoGravity = .resizeAspect
        layer = fresh
        synchronizer.addRenderer(fresh)
    }

    private func tick() {
        // 音频救火：挂了 audioRenderer 却迟迟喂不进一帧，时间轴会被它拖死，
        // 表现和之前那次全黑屏一模一样。到点就摘下，退回纯视频。
        if audioAttached, audioNext == audioStartIndex, Date() > audioDeadline {
            detachAudio()
        }
        // 渲染器自己报错就别留着了，顺便把原因写在画面上
        if audioAttached, audioRenderer.status == .failed {
            audioNote = "音频渲染器失败：\(audioRenderer.error?.localizedDescription ?? "未知")"
            detachAudio()
        }
        if layer.status == .failed {
            // 自愈要节流：重喂之后要等网络把关键帧取回来才会恢复，
            // 每 200ms 都 flush 一次反而永远等不到那一帧
            let now = Date()
            if now.timeIntervalSince(lastRecoverAt) > 0.4 {
                lastRecoverAt = now
                recoverCount += 1
                if recoverCount > 8 {
                    if failed == nil {
                        failed = "解码器重置（\(layer.error?.localizedDescription ?? "硬件解码器不可用"))"
                    }
                } else {
                    recoverDecoder()
                }
            }
        }
        // 进度以 synchronizer 的时间轴为准。
        // 不能用「已经喂到第几帧」去估：图层有缓冲，喂进去不等于放到了那里。
        let t = synchronizer.currentTime().seconds
        if t.isFinite, t >= 0, duration > 0 {
            position = min(t, duration)
        }
        // 「播完」必须同时满足：真的喂过帧 + 走到结尾。
        // 少了 videoNext > 0 这个条件就会连环触发：load 失败时 duration 还是上一集的，
        // position 也停在上一集末尾，于是 tick 一次又一次判定播完，
        // playNext 一秒钟能跳几十集，内存和连接池一起爆 —— 表现为闪退。
        if duration > 1, position >= duration - 0.2, !reachedEnd, videoNext > 0 {
            reachedEnd = true
            isPlaying = false
            synchronizer.setRate(0, time: synchronizer.currentTime())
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

        isLoading = true
        failed = nil
        position = startAt
        lastPts = startAt
        reachedEnd = false
        recoverCount = 0
        firstEnqueued = false
        audioFirstMarked = false
        // 时长必须清零：解析成功前它还是上一集的值，
        // 留着的话 tick 会拿旧的 duration 去比新的 position，误判成播完
        duration = 0
        videoNext = 0
        audioNext = 0
        // 先停时间轴再清队列，否则 synchronizer 还在推进旧片段的帧
        synchronizer.setRate(0, time: .zero)
        rebuildLayer()
        audioRenderer.flush()

        DebugTrace.mark("engine.load: startAt=\(Int(startAt.isFinite ? startAt : 0))")
        // 索引必须放后台解析。头部按阶梯最多会取到 2MB，
        // 在主线程 parse 会把整个界面卡住 —— 表现就是点了返回却没反应、
        // 或者界面「后台在加载数据」那种僵死感。
        let head = session.info.plainHead
        // startAt 可能是脏数据：CMTime(seconds: NaN) 不崩，
        // 但后面 Int64(NaN * timescale) 直接 trap，防线在这里撤掉
        let target = startAt.isFinite ? startAt : 0
        Task.detached(priority: .userInitiated) { [weak self] in
            let parsed = try? MP4Index.parse(head)
            // 走一个 @MainActor 方法回主线程，而不是嵌套闭包里解包 self：
            // 后者会被判成「在并发代码里引用可变捕获」，Swift 6 是错误。
            await self?.applyOnMain(index: parsed, session: session, startAt: target, gen: gen)
        }
    }

    @MainActor
    private func applyOnMain(index parsed: MP4Index?, session: StreamSession, startAt: Double, gen: Int) {
        guard generation == gen else { return }
        apply(index: parsed, session: session, startAt: startAt, gen: gen)
    }

    /// 索引解析完成后的装配，回到主线程执行
    private func apply(index parsed: MP4Index?, session: StreamSession, startAt rawStart: Double, gen: Int) {
        // Swift 早就不允许参数位置的 var（编译器会把它当参数标签），
        // 恢复位置用局部变量承接
        var startAt = rawStart
        // 无论成败都要解除 loading：否则这条卡片会永远停在「准备中」，
        // 后面再有 activate() 也不会重试
        defer { isLoading = false }
        guard let index = parsed else {
            failed = "mp4 索引解析失败"
            DebugTrace.mark("apply: 索引解析失败")
            return
        }
        DebugTrace.mark("apply: 索引解析完成")
        guard var v = index.video else {
            failed = "没有视频轨"
            DebugTrace.mark("apply: 没有视频轨")
            return
        }
        videoTrack = v
        audioTrack = index.audio
        duration = Double(v.dts.last ?? 0) / Double(v.timescale)
        if let a = index.audio, (a.dts.last ?? 0) > 0 {
            duration = max(duration, Double(a.dts.last ?? 0) / Double(a.timescale))
        }

        DebugTrace.mark("apply: duration 计算完成")
        // 恢复观看的位置必须钳进本集时长内：上次退出时保存的 position
        // 可能正好是结尾（position >= duration），直接用会让 videoNext
        // 落在最后一帧、tick 立刻判播完去连播，行为像闪退一样难看。
        // 记录本身也允许脏数据（手工改过的 UserDefaults、旧版本残留）。
        if duration > 1 {
            startAt = min(max(startAt, 0), duration - 0.5)
        } else if startAt < 0 {
            startAt = 0
        }

        DebugTrace.mark("apply: 视频格式描述前")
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
        videoStartIndex = videoNext
        timelineStarted = false

        // ---- 音频 ----
        // 只有音频轨道、参数集、采样表三者齐全才挂 audioRenderer：
        // synchronizer 会等所有挂上去的 renderer 都有数据才推进时间轴，
        // 音频一旦取不到帧，画面就一帧都不显示 —— 之前那次全黑屏就是这个。
        if var a = index.audio, let aInfo = session.info.audio {
            if let aDesc = a.makeFormatDescription() {
                audioTrack = a
                audioDesc = aDesc
                audioSource = makeSource(aInfo)
                audioNext = previousSync(at: sampleIndex(at: startAt, track: a), track: a)
                audioStartIndex = audioNext
                audioDeadline = Date().addingTimeInterval(1.5)
                if !audioAttached {
                    audioRenderer.volume = 1.0
                    audioRenderer.isMuted = false
                    synchronizer.addRenderer(audioRenderer)
                    audioAttached = true
                }
                audioNote = nil
            } else {
                audioTrack = nil
                audioDesc = nil
                audioSource = nil
                detachAudio()
                audioNote = "音频格式描述失败 status=\(a.formatStatus) asc=\(a.audioConfig.count)B"
            }
        } else {
            audioTrack = nil
            audioDesc = nil
            audioSource = nil
            detachAudio()
            // 三环里断在哪一环，直接说出来，不用再靠猜
            if index.audio == nil {
                audioNote = "音频索引缺失（moov 里没解出 soun 轨）"
            } else {
                audioNote = "音频采样表缺失（streamOpen 没返回 audio）"
            }
        }

        // 每次开播都确认音频会话是活的。从后台回来、或被别的 App 抢占之后，
        // setActive(true) 的效果会失效，不重新激活就是「有画面、一点声都没有」。
        try? AVAudioSession.sharedInstance().setActive(true)

        DebugTrace.mark("apply: 装配完成，准备起步")
        // 时间轴先停在起始位置：等音视频都喂进至少一帧再走。
        // 一开始就 setRate(1) 的话，synchronizer 会等没数据的 renderer，
        // 画面就一直停着 —— 那几秒在用户眼里就是黑屏。
        synchronizer.setRate(0, time: CMTime(seconds: startAt, preferredTimescale: 600))
        isPlaying = true
        DebugTrace.mark("apply: 泵已启动")
        startPump(gen: gen, startAt: startAt)
    }

    /// 音频轨不可用时把 audioRenderer 摘下来，退回纯视频。
    /// 留着它但不喂帧，会让整个时间轴永远停住。
    private func detachAudio() {
        guard audioAttached else { return }
        synchronizer.removeRenderer(audioRenderer, at: .zero)
        audioRenderer.flush()
        audioAttached = false
    }

    func play() {
        guard !isPlaying else { return }
        isPlaying = true
        // 解码器可能还卡在 failed：先自愈再恢复，否则点两下屏幕也没画面
        if layer.status == .failed {
            recoverCount = 0
            recoverDecoder()
        } else if timelineStarted {
            // 还没开始走就交给 pumpOnce：它会在音视频首帧到齐后自己启动
            synchronizer.setRate(rate, time: synchronizer.currentTime())
        }
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        // 视频可以停在当前帧、不必 flush，音频不行：
        // AVSampleBufferAudioRenderer 已经把数据交给音频硬件，setRate(0) 之后
        // 队列里积压的那几十帧照样放完。于是「按了暂停还在响、而且比画面慢半拍」，
        // 和另一个播放器的声音叠起来就是两条声。
        synchronizer.setRate(0, time: synchronizer.currentTime())
        if audioAttached {
            audioRenderer.flush()
            if let a = audioTrack {
                // 时间轴可能还是 invalid（NaN），拿 position 兜底
                let raw = synchronizer.currentTime().seconds
                let at = (raw.isFinite && raw >= 0) ? raw : position
                audioNext = previousSync(at: sampleIndex(at: at, track: a), track: a)
                audioStartIndex = audioNext
            }
        }
    }

    func seek(to seconds: Double) {
        guard let v = videoTrack else { return }
        guard seconds.isFinite else { return }
        let upper = duration.isFinite && duration > 0 ? duration : seconds
        let s = max(0, min(upper, seconds))
        position = s
        lastPts = s
        reachedEnd = false
        synchronizer.setRate(0, time: .zero)
        layer.flush()
        audioRenderer.flush()
        videoNext = previousSync(at: sampleIndex(at: s, track: v), track: v)
        // 音频游标也要跟着跳，否则声音还停在原处
        if let a = audioTrack { audioNext = previousSync(at: sampleIndex(at: s, track: a), track: a) }
        // 暂停状态下也回到 s：rate=0 会停在那里，pump 喂的帧显示成静止画面
        synchronizer.setRate(isPlaying ? rate : 0, time: CMTime(seconds: s, preferredTimescale: 600))
    }

    func stop() {
        generation += 1
        pumpTask?.cancel()
        synchronizer.setRate(0, time: .zero)
        layer.flush()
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
        rate = r
        if isPlaying {
            synchronizer.setRate(r, time: synchronizer.currentTime())
        }
    }

    private func stopSources() {
        videoSource?.invalidate()
        audioSource?.invalidate()
        videoSource = nil
        audioSource = nil
    }

    // MARK: - 索引换算

    private func sampleIndex(at seconds: Double, track: MP4TrackIndex) -> Int {
        // 这里是全流程唯一的时间→下标换算口，必须挡住脏时间。
        // synchronizer.currentTime() 在时间轴还没设好时返回 CMTime.invalid，
        // .seconds 就是 NaN；Int64(NaN) 是 Swift 运行时 trap —— 进程直接没，
        // 没有任何 catch 能接住。续播闪退就是这条路上炸的。
        guard track.dts.count > 0, seconds.isFinite else { return 0 }
        let scaled = seconds * Double(track.timescale)
        guard scaled.isFinite, scaled > 0 else { return 0 }
        // 超大值同样不能直接转：Int64(1e30) 一样 trap
        let last = track.dts.count - 1
        guard scaled < 9.0e18, scaled <= Double(track.dts[last]) else { return last }
        let target = Int64(scaled)
        var lo = 0, hi = last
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
    /// 双重限流：时间轴上跑到 currentTime + lookahead 就停，
    /// 再叠图层自己的 isReadyForMoreMediaData。挂上 synchronizer 之后
    /// 时间是真实的，无限喂只会把内存撑爆并打满 HTTP 连接池。
    private func pumpOnce(gen: Int) -> Bool {
        guard gen == generation else { return false }
        guard isPlaying else { return false }
        guard let v = videoTrack, let vDesc = videoDesc else { return false }
        guard let source = videoSource else { return false }

        let delta = source.info.delta
        let horizon = synchronizer.currentTime().seconds + lookahead
        var fed = false

        // ---- 视频 ----
        while videoNext < v.count {
            if !layer.isReadyForMoreMediaData { break }
            let t = Double(v.pts[videoNext]) / Double(v.timescale)
            if t > horizon { break }
            if let plain = source.cached(videoNext) {
                if plain.isEmpty {
                    // 越界跳过的尾部帧：占位空数据，直接掠过，别再发请求
                    videoNext += 1
                    continue
                }
                enqueueVideo(plain, index: videoNext, desc: vDesc, track: v)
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

        // ---- 音频 ----
        // 音频有自己的游标：它的采样时刻和视频轴是两套，不能共用 videoNext。
        // 只有在音频轨道确实挂上 synchronizer 时才喂，否则喂了也没人播。
        if audioAttached, let a = audioTrack, let aDesc = audioDesc, let aSource = audioSource {
            while audioNext < a.count {
                if !audioRenderer.isReadyForMoreMediaData { break }
                let at = Double(a.pts[audioNext]) / Double(a.timescale)
                if at > horizon { break }
                if let plain = aSource.cached(audioNext) {
                    if !plain.isEmpty {
                        enqueueAudio(plain, index: audioNext, desc: aDesc, track: a)
                    }
                    audioNext += 1
                } else {
                    let from = audioNext
                    // 音频帧比视频小得多，一次多取一些，少发几趟请求
                    let to = min(a.count, audioNext + batch * 3)
                    Task {
                        await aSource.fetch(
                            samples: from..<to,
                            plainOffsets: a.offsets,
                            sizes: a.sizes,
                            delta: aSource.info.delta
                        )
                    }
                    break
                }
            }
        }

        // 两边的首帧都到位了才启动时间轴
        if !timelineStarted,
           videoNext > videoStartIndex,
           !audioAttached || audioNext > audioStartIndex {
            timelineStarted = true
            DebugTrace.mark("playing: 时间轴启动 rate=\(rate)")
            synchronizer.setRate(rate, time: synchronizer.currentTime())
        }

        return fed
    }

    private func enqueueVideo(_ plain: Data, index: Int, desc: CMFormatDescription, track: MP4TrackIndex) {
        if !firstEnqueued {
            firstEnqueued = true
            DebugTrace.mark("playing: 首帧已入队")
        }
        // 索引数组可能不等长：stts/stsz/stco/stss 各自解析，任何一个短了都会
        // 让 track.pts[index] 越界 —— Swift 数组越界是直接崩溃，没法 catch。
        // 分类页进去选某一集闪退，就是这么来的。
        guard index >= 0,
              index < track.pts.count,
              index < track.durations.count,
              index < track.dts.count else { return }
        guard let sample = makeSample(
            plain, desc: desc,
            pts: track.pts[index], duration: Int64(track.durations[index]),
            dts: track.dts[index], timescale: track.timescale,
            isSync: track.isSync[index]
        ) else { return }
        // failed 状态下 enqueue 会抛 Objective-C 异常，Swift 没法 catch ——
        // 就是「首帧已入队之后立刻闪退」。flush 清不掉 failed，必须在入队前拦。
        if layer.status == .failed {
            let now = Date()
            if now.timeIntervalSince(lastRecoverAt) > 0.4 {
                lastRecoverAt = now
                recoverCount += 1
                if recoverCount > 8 {
                    if failed == nil {
                        failed = "解码器重置（\(layer.error?.localizedDescription ?? "未知")）"
                    }
                } else {
                    recoverDecoder()
                }
            }
            return
        }
        layer.enqueue(sample)

        // 又能正常收帧了：把自愈计数和解码器类错误提示一起清掉，
        // 否则后台切回来报过一次「解码器重置」就一直挂在屏幕上
        if layer.status == .rendering {
            recoverCount = 0
            if let f = failed, f.hasPrefix("解码器重置") { failed = nil }
        }
    }

    private func enqueueAudio(_ plain: Data, index: Int, desc: CMFormatDescription, track: MP4TrackIndex) {
        guard index >= 0,
              index < track.pts.count,
              index < track.durations.count,
              index < track.dts.count else { return }
        guard let sample = makeSample(
            plain, desc: desc,
            pts: track.pts[index], duration: Int64(track.durations[index]),
            dts: track.dts[index], timescale: track.timescale,
            isSync: true
        ) else { return }
        if !audioFirstMarked {
            audioFirstMarked = true
            DebugTrace.mark("playing: 首音频帧入队")
        }
        // 同上：failed 之后 enqueue 会抛异常直接崩。
        // 音频救不回来就退回纯视频，画面不能跟着一起没
        if audioRenderer.status == .failed {
            audioNote = "音频解码失败，已退回无声（\(audioRenderer.error?.localizedDescription ?? "未知")）"
            DebugTrace.mark("audio: 解码失败已摘除")
            detachAudio()
            return
        }
        audioRenderer.enqueue(sample)
    }

    /// 一段明文（AVCC，带 4 字节长度前缀）打包成 CMSampleBuffer
    /// sampleCount 对视频恒为 1（一个编码帧就是一个 sample）；
    /// 对压缩音频必须传这一帧解出的 PCM 样本数（AAC 是 1024），
    /// 传 1 会让 AVSampleBufferAudioRenderer 与 ASBD 的 mFramesPerPacket 对不上，
    /// 直接进入 .failed —— 就是那句 "The operation could not be completed"。
    private func makeSample(
        _ data: Data, desc: CMFormatDescription,
        pts: Int64, duration: Int64, dts: Int64, timescale: Int32, isSync: Bool,
        sampleCount: CMItemCount = 1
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
            sampleCount: sampleCount,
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
        /// 可替换：换集时播放器会换一张新图层，这里要跟着换上去
        var videoLayer: AVSampleBufferDisplayLayer

        init(videoLayer: AVSampleBufferDisplayLayer) {
            self.videoLayer = videoLayer
            super.init(frame: .zero)
            backgroundColor = .black
            self.layer.addSublayer(videoLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func swap(to next: AVSampleBufferDisplayLayer) {
            guard videoLayer !== next else { return }
            videoLayer.removeFromSuperlayer()
            videoLayer = next
            next.videoGravity = .resizeAspect
            self.layer.addSublayer(next)
            setNeedsLayout()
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
        uiView.swap(to: layer)
        if uiView.videoLayer.frame != uiView.bounds {
            uiView.setNeedsLayout()
        }
    }
}
