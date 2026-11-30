import Foundation
import SwiftUI
import AVKit
import Combine

/// 全局状态。四个 tab 共用一份，播放器也挂在它上面。
@MainActor
final class AppStore: ObservableObject {

    // MARK: 首页
    @Published var homeDramas: [Drama] = []
    @Published var homeBoard: String = "hot"
    @Published var loadingHome = false
    private var homeCache: [String: [Drama]] = [:]

    // MARK: 分类
    @Published var genre: Genre = .shortPlay
    @Published var filter = BrowseFilter()
    @Published var dimensions: [FilterDimension] = []
    @Published var browseItems: [Drama] = []
    @Published var loadingBrowse = false
    @Published var loadingMore = false
    @Published var loadingFilters = false
    private var nextOffset = 0
    private var hasMore = true

    // MARK: 搜索
    @Published var query: String = ""
    @Published var results: [Drama] = []
    @Published var searching = false

    // MARK: 收藏 / 历史
    @Published var favorites: [Drama] = []
    @Published var history: [HistoryEntry] = []

    // MARK: 详情
    @Published var detail: Drama?
    @Published var episodes: [Episode] = []
    @Published var loadingEpisodes = false

    // MARK: 播放
    @Published var playStatus: String?
    @Published var playTarget: PlayTarget?
    @Published var autoNext = true
    @Published var quality: String = "720p"
    @Published var message: String?
    @Published var bootState: String = "初始化…"

    /// 从历史点进来时要跳到的时间（秒）
    var resumeSeconds: Double = 0

    private var prepared: [String: URL] = [:]
    private var preparing: Set<String> = []
    /// 下载专用会话。默认 shared 的连接数偏保守，预取多集时会排队。
    private let downloadSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private var tempFiles: [URL] = []
    private let favKey = "hongguo.favorites.v1"
    private let hisKey = "hongguo.history.v1"

    init() {
        if Chain.shared.isReady {
            let st = Chain.shared.selfTest()
            let md5Ok = (st["md5Ok"] as? Bool) ?? false
            let sm3Ok = (st["sm3Ok"] as? Bool) ?? false
            bootState = md5Ok && sm3Ok ? "运行时就绪" : "运行时自检异常"
        } else {
            bootState = Chain.shared.bootError ?? "运行时未加载"
        }
        loadFavorites()
        loadHistory()
        Chain.shared.warmUpDecryptor()
    }

    // MARK: - 首页

    func loadHome(force: Bool = false) async {
        if loadingHome { return }
        if !force, let cached = homeCache[homeBoard], !cached.isEmpty {
            homeDramas = cached
            return
        }
        loadingHome = true
        message = nil
        defer { loadingHome = false }
        do {
            let list = try await Upstream.shared.rank(homeBoard, limit: 20)
            homeCache[homeBoard] = list
            homeDramas = list
        } catch {
            message = error.localizedDescription
        }
    }

    func switchBoard(_ board: String) async {
        guard board != homeBoard else { return }
        homeBoard = board
        if let cached = homeCache[board], !cached.isEmpty {
            homeDramas = cached
        }
        await loadHome(force: true)
    }

    // MARK: - 分类

    func loadFilters() async {
        if loadingFilters || !dimensions.isEmpty { return }
        loadingFilters = true
        defer { loadingFilters = false }
        do {
            dimensions = try await Upstream.shared.filters(genre: genre.rawValue)
        } catch {
            message = error.localizedDescription
        }
    }

    func switchGenre(_ g: Genre) async {
        guard g != genre else { return }
        genre = g
        filter = BrowseFilter(genre: g.rawValue)
        dimensions = []
        browseItems = []
        nextOffset = 0
        hasMore = true
        await loadFilters()
        await loadBrowse(reset: true)
    }

    func loadBrowse(reset: Bool = false) async {
        if reset {
            if loadingBrowse { return }
            nextOffset = 0
            hasMore = true
            browseItems = []
        } else {
            if loadingMore || !hasMore { return }
        }
        if reset { loadingBrowse = true } else { loadingMore = true }
        message = nil
        defer {
            loadingBrowse = false
            loadingMore = false
        }

        do {
            let shown = browseItems.map { $0.id }
            let page = try await Upstream.shared.browse(
                filter, offset: nextOffset, limit: 18,
                shown: reset ? [] : shown
            )
            if reset {
                browseItems = page.items
            } else {
                let exist = Set(browseItems.map { $0.id })
                browseItems.append(contentsOf: page.items.filter { !exist.contains($0.id) })
            }
            nextOffset = page.nextOffset
            hasMore = page.hasMore
        } catch {
            message = error.localizedDescription
        }
    }

    /// 点某一维度的某个选项；再点一次取消
    func select(_ dimensionId: String, optionId: String) async {
        var changed = true
        switch dimensionId {
        case "category_dim_theme":
            filter.theme = filter.theme == optionId ? "" : optionId
        case "category_dim_role":
            filter.role = filter.role == optionId ? "" : optionId
        case "category_dim_epoch":
            filter.epoch = filter.epoch == optionId ? "" : optionId
        case "sort":
            filter.sort = optionId
        case "gender":
            filter.gender = filter.gender == optionId ? "" : optionId
        case "online_time":
            filter.days = filter.days == optionId ? "" : optionId
        default:
            changed = false
        }
        guard changed else { return }
        await loadBrowse(reset: true)
    }

    func clearFilters() async {
        filter = BrowseFilter(genre: genre.rawValue)
        await loadBrowse(reset: true)
    }

    func selectedValue(_ dimensionId: String) -> String {
        switch dimensionId {
        case "category_dim_theme": return filter.theme
        case "category_dim_role": return filter.role
        case "category_dim_epoch": return filter.epoch
        case "sort": return filter.sort
        case "gender": return filter.gender
        case "online_time": return filter.days
        default: return ""
        }
    }

    // MARK: - 搜索

    func search() async {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        searching = true
        message = nil
        defer { searching = false }
        do {
            results = try await Upstream.shared.search(keyword)
            if results.isEmpty { message = "没有找到相关短剧" }
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: - 收藏

    private func loadFavorites() {
        guard let data = UserDefaults.standard.data(forKey: favKey),
              let list = try? JSONDecoder().decode([Drama].self, from: data) else { return }
        favorites = list
    }

    private func saveFavorites() {
        guard let data = try? JSONEncoder().encode(favorites) else { return }
        UserDefaults.standard.set(data, forKey: favKey)
    }

    func isFavorite(_ drama: Drama) -> Bool {
        favorites.contains { $0.id == drama.id }
    }

    func toggleFavorite(_ drama: Drama) {
        if let idx = favorites.firstIndex(where: { $0.id == drama.id }) {
            favorites.remove(at: idx)
        } else {
            favorites.insert(drama, at: 0)
        }
        saveFavorites()
    }

    // MARK: - 历史

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: hisKey),
              let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else { return }
        history = list
    }

    private func saveHistory() {
        guard let data = try? JSONEncoder().encode(Array(history.prefix(60))) else { return }
        UserDefaults.standard.set(data, forKey: hisKey)
    }

    func recordProgress(dramaId: String, dramaTitle: String, cover: String,
                        episodeIndex: Int, episodeId: String,
                        position: Double, duration: Double) {
        guard duration > 0 else { return }
        let entry = HistoryEntry(
            dramaId: dramaId, dramaTitle: dramaTitle, cover: cover,
            episodeIndex: episodeIndex, episodeId: episodeId,
            position: position, duration: duration, updatedAt: Date()
        )
        history.removeAll { $0.dramaId == dramaId }
        history.insert(entry, at: 0)
        saveHistory()
    }

    func history(for dramaId: String) -> HistoryEntry? {
        history.first { $0.dramaId == dramaId }
    }

    /// 分类页是否还有下一页
    var hasMoreItems: Bool { hasMore }

    func removeHistory(dramaId: String) {
        history.removeAll { $0.dramaId == dramaId }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    // MARK: - 详情

    func open(_ drama: Drama) async {
        detail = drama
        episodes = []
        loadingEpisodes = true
        message = nil
        resumeSeconds = 0
        defer { loadingEpisodes = false }
        do {
            episodes = try await Upstream.shared.episodes(seriesId: drama.id)
            if let first = episodes.first {
                // 预热流式会话（只取 192KB 头部）。不再延迟 1 秒：
                // 用户点进去就要立刻播，晚 1 秒等于白等
                let vid = first.id
                Task { _ = await makeStreamSession(vid: vid) }
            }
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: - 播放

    /// 从详情页点某一集
    func play(_ episode: Episode) async {
        guard let drama = detail else { return }
        await startPlayback(drama: drama, episode: episode, resume: 0)
    }

    /// 从历史记录继续
    func resume(_ entry: HistoryEntry) async {
        message = nil
        DebugTrace.mark("resume: 第\(entry.episodeIndex + 1)集 pos=\(Int(entry.position))")
        do {
            let eps = try await Upstream.shared.episodes(seriesId: entry.dramaId)
            DebugTrace.mark("resume: episodes 到手")
            guard let ep = eps.first(where: { $0.index == entry.episodeIndex }) ?? eps.first else {
                throw HGError("这部剧已经没有可播的集了")
            }
            let drama = Drama(
                id: entry.dramaId, title: entry.dramaTitle, cover: entry.cover,
                intro: "", episodeCount: eps.count, playCount: 0
            )
            detail = drama
            episodes = eps
            await startPlayback(drama: drama, episode: ep, resume: entry.position)
        } catch {
            message = error.localizedDescription
        }
    }

    private func startPlayback(drama: Drama, episode: Episode, resume: Double) async {
        // 不再先下载整集：直接进播放页，边看边取
        let placeholder = URL(string: "hgstream://\(episode.id).mp4")
            ?? URL(fileURLWithPath: "/dev/null")
        playStatus = nil
        resumeSeconds = resume
        playTarget = PlayTarget(
            dramaId: drama.id,
            dramaTitle: drama.title,
            cover: drama.cover,
            episodeId: episode.id,
            episodeIndex: episode.index,
            episodeCount: episodes.count,
            file: placeholder,
            quality: quality,
            definition: ""
        )
        DebugTrace.mark("startPlayback: playTarget 已设置")
        prefetchNext(after: episode, delay: 0)
    }

    /// 流式建不起来时的兜底：走整集下载（正常路径不该走到这里）
    func fallbackFile(vid: String) async -> URL? {
        guard let ep = episodes.first(where: { $0.id == vid }) else { return nil }
        return try? await prepare(ep)
    }

    /// 换清晰度：清掉这一集的缓存再取
    func changeQuality(_ q: String) async {
        guard q != quality else { return }
        quality = q
        guard let target = playTarget,
              let drama = detail,
              let ep = episodes.first(where: { $0.id == target.episodeId }) else { return }
        prepared[ep.id] = nil
        let pos = resumeSeconds
        await startPlayback(drama: drama, episode: ep, resume: pos)
    }

    func playNext() {
        guard let target = playTarget, let drama = detail else { return }
        guard let idx = episodes.firstIndex(where: { $0.index == target.episodeIndex }) else { return }
        guard idx + 1 < episodes.count else {
            message = "已经是最后一集了"
            return
        }
        let next = episodes[idx + 1]
        resumeSeconds = 0
        Task { await startPlayback(drama: drama, episode: next, resume: 0) }
    }

    func playPrevious() {
        guard let target = playTarget, let drama = detail else { return }
        guard let idx = episodes.firstIndex(where: { $0.index == target.episodeIndex }), idx > 0 else { return }
        let prev = episodes[idx - 1]
        resumeSeconds = 0
        Task { await startPlayback(drama: drama, episode: prev, resume: 0) }
    }

    func playEpisode(at index: Int) {
        guard let drama = detail, index >= 0, index < episodes.count else { return }
        let ep = episodes[index]
        resumeSeconds = 0
        Task { await startPlayback(drama: drama, episode: ep, resume: 0) }
    }

    // MARK: - 取流缓存

    private func prepare(_ episode: Episode) async throws -> URL {
        if let cached = prepared[episode.id],
           FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }
        if preparing.contains(episode.id) {
            for _ in 0..<160 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let cached = prepared[episode.id] { return cached }
            }
            throw HGError("这一集准备超时")
        }
        preparing.insert(episode.id)
        defer { preparing.remove(episode.id) }

        playStatus = "正在取流第 \(episode.index + 1) 集…"
        let info = try await Chain.shared.playback(vid: episode.id, quality: quality)
        guard let url = URL(string: info.url) else { throw HGError("直链非法") }

        let label = info.definition.isEmpty ? "" : "（\(info.definition)）"
        playStatus = "正在下载第 \(episode.index + 1) 集\(label)…"
        let (data, response) = try await downloadSession.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw HGError("下载失败（HTTP \(code)）")
        }

        var output = data
        if !info.spadeA.isEmpty {
            playStatus = "正在解密…"
            // 走后台上下文，主线程不被占住，播放才不会一顿
            guard let plain = await Chain.shared.decryptAsync(spadeBase64: info.spadeA, cipher: data) else {
                throw HGError("解密失败（片源可能是 ver2 / AES-GCM）")
            }
            output = plain
        }

        let file = cacheDirectory.appendingPathComponent("hg-\(episode.id).mp4")
        try output.write(to: file, options: Data.WritingOptions.atomic)
        prepared[episode.id] = file
        memorize(file)
        return file
    }

    /// 解密后的剧集落在 Caches，重启 App 后还能复用
    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("episodes", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func prefetch(_ episode: Episode, delay: Double) {
        guard prepared[episode.id] == nil, !preparing.contains(episode.id) else { return }
        Task {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            _ = try? await prepare(episode)
        }
    }

    /// 一次预取后面两集：下一集要能秒切，再下一集兜底快速连点
    private func prefetchNext(after episode: Episode, delay: Double) {
        guard autoNext else { return }
        guard let idx = episodes.firstIndex(where: { $0.id == episode.id }) else { return }
        // 预热的是会话索引，不是整集文件：只多取 512KB 头部
        for offset in 1...2 {
            let target = idx + offset
            guard target < episodes.count else { break }
            let vid = episodes[target].id
            Task {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                _ = await makeStreamSession(vid: vid)
            }
        }
    }

    // MARK: - 流式播放

    /// 只取头部 512KB 就能起播：之后播到哪取到哪，不用等整集下载。
    func makeStreamSession(vid: String) async -> StreamSession? {
        // 会话复用：同一集第二次进来直接命中，不再走签名和索引
        if let cached = sessionCache[vid] { return cached }
        if building.contains(vid) {
            for _ in 0..<80 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if let cached = sessionCache[vid] { return cached }
            }
            return nil
        }
        building.insert(vid)
        defer { building.remove(vid) }

        do {
            // playback 必须放到后台跑。它内部要拿 JS 上下文的锁，
            // 锁被后台的签名线程占着的时候，在 MainActor 上等锁会把主线程整个挂住 ——
            // 表现就是播放页点左上角返回完全没反应，像被什么挡住了。
            // quality 是主线程上的属性，detached 闭包里不能隐式读，先在外部取出来。
            let q = quality
            let info: PlaybackInfo
            do {
                info = try await Task.detached(priority: .userInitiated) {
                    try await Chain.shared.playback(vid: vid, quality: q)
                }.value
            } catch {
                lastStreamError = "请求失败：\(error.localizedDescription)"
                return nil
            }
            guard let url = URL(string: info.url), !info.spadeA.isEmpty else {
                lastStreamError = "播放地址为空"
                return nil
            }

            // 头部按阶梯取，不再一刀切。实测 8 部剧里 moov 最大 254KB，
            // moov 的大小随剧集长度差别很大：短剧 90KB 就够，长剧可能几百 KB。
            // 切太小会让一部分剧 streamOpen 直接返回空 —— 那条就永远黑屏，
            // 而且报错只在最后一条上显示出来，看起来像是「只有某几条坏」。
            // 所以首档给 320KB（8 部全中），慢的才继续往上试。
            let ladder = [327_680, 786_432, 2_097_152]
            var total = 0
            var parsed: StreamInit?
            var headBytes = 0

            for limit in ladder {
                var req = URLRequest(url: url)
                req.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range")
                req.timeoutInterval = 15
                let (head, response) = try await downloadSession.data(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode < 400 else {
                    lastStreamError = "取头部失败 HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"
                    return nil
                }

                var size = 0
                if let cr = http.value(forHTTPHeaderField: "content-range"),
                   let slash = cr.lastIndex(of: "/") {
                    size = Int(cr[cr.index(after: slash)...]) ?? 0
                }
                if size <= 0 { size = head.count }
                total = size
                headBytes = head.count

                if let done = await Chain.shared.streamOpenAsync(
                    head: head, fileLen: total, spadeBase64: info.spadeA, sid: vid
                ) {
                    parsed = done
                    break
                }
                // 这次已经取到文件末尾还是解析不出，再放大没有意义
                if head.count < limit { break }
            }

            guard let parsed = parsed else {
                lastStreamError = "流式索引建立失败（头部 \(headBytes) 字节内找不到 moov）"
                return nil
            }

            let session = StreamSession(vid: vid, sourceURL: url, info: parsed)
            sessionCache[vid] = session
            sessionOrder.append(vid)
            trimSessions()
            lastStreamError = nil
            return session
        } catch {
            lastStreamError = "请求失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 只留最近几个，避免几十个解密会话占内存。
    /// 首屏正在用的和正在播的不能被销毁，否则滑回去会退回封面。
    private func trimSessions() {
        // 上限要盖住「首页预建的 6 条 + 正在播的 1 条 + 详情页预取」，否则
        // 刚建好的首屏会话会被这里清掉，滑回去只剩封面
        guard sessionOrder.count > 16 else { return }
        let protected = Set(feedSessions.values.map { $0.vid })
        var i = 0
        while sessionOrder.count > 16 && i < sessionOrder.count {
            let vid = sessionOrder[i]
            if protected.contains(vid) || vid == playTarget?.episodeId {
                i += 1
                continue
            }
            sessionOrder.remove(at: i)
            sessionCache[vid]?.tearDown()
            sessionCache[vid] = nil
        }
    }

    // MARK: - 沉浸流

    /// 首页竖滑流：榜单里的每部剧取第 1 集
    @Published var feedItems: [FeedItem] = []
    @Published var feedLoading = false
    @Published var feedIndex: Int = 0

    private var feedPrepared: [String: URL] = [:]

    /// 每条一个流式会话，滑动时直接换 player，不下载整集
    @Published var feedSessions: [String: StreamSession] = [:]
    /// 最近一次取流失败的原因，直接显示在首屏，免得只能靠猜
    @Published var lastStreamError: String?
    /// 按条目记录失败原因。lastStreamError 是全局的，一条成功后就被清空，
    /// 于是「哪条坏了」完全看不出来 —— 只能看到某一条纯黑。
    @Published var feedErrors: [String: String] = [:]
    /// 解密会话池：建好就留着，同一集再进直接命中，不再签名/索引/解密
    private var sessionCache: [String: StreamSession] = [:]
    private var sessionOrder: [String] = []
    private var building: Set<String> = []
    private var feedSessionOrder: [String] = []

    func loadFeed(force: Bool = false) async {
        if !feedItems.isEmpty && !force { return }
        if feedLoading { return }
        feedLoading = true
        defer { feedLoading = false }
        do {
            let rows = try await Upstream.shared.rank(homeBoard, limit: 8)
            // 详情必须并发拉：8 部剧串行请求，每部几百毫秒，光这一步就要三四秒，
            // 全部建完才出首屏 —— 这正是「首页加载太慢」的主因。
            // Upstream 没有共享可变状态，episodes() 并发调用是安全的。
            let fetched: [FeedItem] = await withTaskGroup(of: (Int, FeedItem?).self) { group in
                for (i, drama) in rows.prefix(8).enumerated() {
                    group.addTask {
                        guard let eps = try? await Upstream.shared.episodes(seriesId: drama.id),
                              let first = eps.first else { return (i, nil) }
                        return (i, FeedItem(drama: drama, episode: first))
                    }
                }
                var out: [(Int, FeedItem)] = []
                for await (i, item) in group {
                    if let item = item { out.append((i, item)) }
                }
                // 按榜单原顺序还原，否则首页顺序每次刷新都在跳
                return out.sorted { $0.0 < $1.0 }.map { $0.1 }
            }
            feedItems = fetched
            // 列表先显示出来，会话在后台建。
            // 第 1 条单独先建（它在首屏，必须最快），其余全部并发。
            // 之前只建 4 条：滑到第 5 条开始就要从零走完
            // 签名 → 取头 → 建索引 → 解首帧，那一段一定慢。
            // 整列表一起建，滑到哪条都已经就绪，这才是「秒开」的前提。
            Task {
                await ensureFeedSessionSync(at: 0)
                await withTaskGroup(of: Void.self) { group in
                    for i in 1..<fetched.count {
                        group.addTask { await self.ensureFeedSessionSync(at: i) }
                    }
                }
            }
        } catch {
            message = (error as? HGError)?.message ?? error.localizedDescription
        }
    }

    /// 为第 index 条准备流式会话（只取头部，不做整集下载）
    func prepareFeed(at index: Int) {
        ensureFeedSession(at: index)
    }

    func feedFile(_ item: FeedItem) -> URL? { feedPrepared[item.drama.id] }

    /// 滑到某条时：为它和前后各一条建立流式会话（只取头部，很轻）
    func feedDidShow(_ index: Int) {
        feedIndex = index
        // 当前 + 前后各一 + 再下一条：抖音也是这个量级
        ensureFeedSession(at: index)
        ensureFeedSession(at: index + 1)
        ensureFeedSession(at: index - 1)
        ensureFeedSession(at: index + 2)
    }

    func ensureFeedSession(at index: Int) {
        Task { await ensureFeedSessionSync(at: index) }
    }

    /// 建好再返回的版本。首页用它按顺序建，
    /// 保证第 1 条一定最先可用 —— 同时发 6 个只会一起去抢 Chain 的 JS 锁，
    /// 谁先拿到谁先好，「第二条」完全可能排在第六个后面，滑过去就是黑的。
    func ensureFeedSessionSync(at index: Int) async {
        guard index >= 0, index < feedItems.count else { return }
        let item = feedItems[index]
        if feedSessions[item.drama.id] != nil { return }
        guard let session = await makeStreamSession(vid: item.episode.id) else {
            // 记到这一条自己头上，否则只有最后一条的错误能看到
            feedErrors[item.drama.id] = lastStreamError ?? "建立流式会话失败"
            return
        }
        feedSessions[item.drama.id] = session
        feedErrors[item.drama.id] = nil
        feedSessionOrder.append(item.drama.id)
        trimFeedSessions()
    }

    func feedSession(_ item: FeedItem) -> StreamSession? {
        sessionCache[item.drama.id] ?? sessionCache[item.episode.id]
    }

    private func trimFeedSessions() {
        // 只从视图字典里摘掉，不销毁会话 —— 生命周期归 sessionCache 管，
        // 否则滑回来的时候命中的是一个已经关掉的会话。
        // 上限要大于「预建条数」，否则刚建好就被自己摘掉，滑过去就是黑屏。
        while feedSessionOrder.count > 10 {
            let key = feedSessionOrder.removeFirst()
            feedSessions[key] = nil
        }
    }

    /// 从沉浸流点进详情
    func openFromFeed(_ item: FeedItem) {
        let drama = item.drama
        openForFeed(drama)
    }

    private func openForFeed(_ drama: Drama) {
        Task {
            await open(drama)
            // 点「去追剧」直接开播。但不要无条件播第一集：
            // open() 可能很慢，用户此时已经在播放页选好了某一集，
            // 这里再 startPlayback(first) 会把他选的覆盖回第一集 ——
            // 表现就是「第一次选集总是播第一集，再选才正常」
            guard playTarget == nil else { return }
            if let first = episodes.first {
                await startPlayback(drama: drama, episode: first, resume: 0)
            }
        }
    }

    private func memorize(_ file: URL) {
        if !tempFiles.contains(file) { tempFiles.append(file) }
        // 缓存留 10 集，再多就删最旧的
        while tempFiles.count > 10 {
            let old = tempFiles.removeFirst()
            try? FileManager.default.removeItem(at: old)
            prepared = prepared.filter { $0.value != old }
        }
    }
}
