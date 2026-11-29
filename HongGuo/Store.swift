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
    @Published var quality: String = "best"
    @Published var message: String?
    @Published var bootState: String = "初始化…"

    /// 从历史点进来时要跳到的时间（秒）
    var resumeSeconds: Double = 0

    private var prepared: [String: URL] = [:]
    private var preparing: Set<String> = []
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
                prefetch(first, delay: 1.0)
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
        do {
            let eps = try await Upstream.shared.episodes(seriesId: entry.dramaId)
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
        do {
            let file = try await prepare(episode)
            playStatus = nil
            resumeSeconds = resume
            playTarget = PlayTarget(
                dramaId: drama.id,
                dramaTitle: drama.title,
                cover: drama.cover,
                episodeId: episode.id,
                episodeIndex: episode.index,
                episodeCount: episodes.count,
                file: file,
                quality: quality,
                definition: ""
            )
            prefetchNext(after: episode, delay: 2.0)
        } catch {
            playStatus = nil
            message = error.localizedDescription
        }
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
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw HGError("下载失败（HTTP \(code)）")
        }

        var output = data
        if !info.spadeA.isEmpty {
            playStatus = "正在解密…"
            guard let plain = Chain.shared.decrypt(spadeBase64: info.spadeA, cipher: data) else {
                throw HGError("解密失败（片源可能是 ver2 / AES-GCM）")
            }
            output = plain
        }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hg-\(episode.id).mp4")
        try output.write(to: file, options: .atomic)
        prepared[episode.id] = file
        memorize(file)
        return file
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

    private func prefetchNext(after episode: Episode, delay: Double) {
        guard autoNext else { return }
        guard let idx = episodes.firstIndex(where: { $0.id == episode.id }),
              idx + 1 < episodes.count else { return }
        prefetch(episodes[idx + 1], delay: delay)
    }

    private func memorize(_ file: URL) {
        if !tempFiles.contains(file) { tempFiles.append(file) }
        while tempFiles.count > 6 {
            let old = tempFiles.removeFirst()
            try? FileManager.default.removeItem(at: old)
            prepared = prepared.filter { $0.value != old }
        }
    }
}
