import Foundation
import CryptoKit

struct HGError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// 一部剧
struct Drama: Identifiable, Hashable, Codable {
    let id: String            // series_id（字符串，避免 2^53 精度丢失）
    var title: String
    var cover: String
    var intro: String
    var episodeCount: Int
    var playCount: Int
}

/// 一集
struct Episode: Identifiable, Hashable {
    let id: String            // vid
    var index: Int
    var title: String
    var duration: Int
}

/// 上游接口。所有请求都带签名，body 先序列化再签名，保证发出去的就是签过的字节。
final class Upstream {
    static let shared = Upstream()

    let apiHost = "api5-normal-sinfonlinea.fqnovel.com"
    private(set) var device = DeviceIdentity.load()

    private let baseQuery: [(String, String)] = [
        ("aid", "8662"),
        ("app_name", "novelread"),
        ("version_code", "72232"),
        ("version_name", "7.2.2.32"),
        ("channel", "audit"),
        ("device_platform", "android"),
        ("device_type", "audit-windows"),
        ("os_version", "12"),
        ("update_version_code", "72232"),
    ]

    private let sessionHeaders = [
        "user-agent": "hongguo-web/1.0",
        "x-tt-store-region": "cn-sh",
        "x-tt-store-region-src": "uid",
        "passport-sdk-version": "5051452",
        "sdk-version": "2",
    ]

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.httpAdditionalHeaders = ["accept-encoding": "gzip, deflate"]
        return URLSession(configuration: cfg)
    }()

    // MARK: - URL

    private func escape(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    func buildURL(path: String, extra: [(String, String)] = [], rticket: Int? = nil, host: String? = nil) -> String {
        var parts: [String] = []
        parts.reserveCapacity(baseQuery.count + extra.count + 2)
        // 顺序必须与服务端 buildUrl 一致：base_query → device_id → extra → _rticket
        for (k, v) in baseQuery { parts.append("\(k)=\(escape(v))") }
        parts.append("device_id=\(escape(device.deviceId))")
        for (k, v) in extra { parts.append("\(k)=\(escape(v))") }
        if let rticket = rticket {
            parts.append("_rticket=\(rticket)")
        }
        return "https://\(host ?? apiHost)\(path)?" + parts.joined(separator: "&")
    }

    // MARK: - 请求

    private func md5UpperHex(_ data: Data) -> String {
        // x-ss-stub 要的是请求体的 MD5 大写十六进制
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    /// 发一次请求。signed=false 用于明文接口（取流那台 host 不校验签名）。
    func call(
        _ method: String,
        _ path: String,
        extra: [(String, String)] = [],
        body: [String: Any]? = nil,
        host: String? = nil,
        signed: Bool = true
    ) async throws -> [String: Any] {
        var payload: Data?
        if let body = body {
            payload = try JSONSerialization.data(withJSONObject: body, options: [])
        }

        let epoch = Int(Date().timeIntervalSince1970)
        var rticket = Int(Date().timeIntervalSince1970 * 1000)
        var urlString = buildURL(path: path, extra: extra, rticket: rticket, host: host)

        // 服务端实测：branch==1 的签名变体会被拒（code 110001），
        // 必须换 _rticket 重拼 URL 再签，最多抖 32 次。
        if signed {
            var attempts = 0
            while Chain.shared.branchOf(url: urlString, body: payload, epoch: epoch) == 1, attempts < 32 {
                rticket += 1
                attempts += 1
                urlString = buildURL(path: path, extra: extra, rticket: rticket, host: host)
            }
        }

        guard let url = URL(string: urlString) else { throw HGError("URL 组装失败") }

        var request = URLRequest(url: url)
        request.httpMethod = method
        for (k, v) in sessionHeaders { request.setValue(v, forHTTPHeaderField: k) }
        // 服务端 buildHeaders 对 GET 也带 content-type，这里保持一致
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "content-type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "accept")
        if let payload = payload {
            request.setValue(md5UpperHex(payload), forHTTPHeaderField: "x-ss-stub")
            request.setValue(String(payload.count), forHTTPHeaderField: "Content-Length")
        }

        if signed {
            let headers = Chain.shared.sign(url: urlString, body: payload, epoch: epoch, device: device)
            if headers.isEmpty {
                throw HGError("签名失败，运行时未就绪")
            }
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        }

        request.httpBody = payload
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HGError("没有 HTTP 响应") }
        if http.statusCode != 200 {
            throw HGError("上游返回 HTTP \(http.statusCode)")
        }
        if data.isEmpty {
            throw HGError("上游返回空响应（通常是风控或签名被拒）")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HGError("响应不是 JSON")
        }
        if let code = json["code"] as? Int, code != 0 {
            let msg = (json["message"] as? String) ?? (json["msg"] as? String) ?? "code=\(code)"
            throw HGError("上游业务错误：\(msg)")
        }
        return json
    }

    // MARK: - 搜索

    func search(_ keyword: String, offset: Int = 0, count: Int = 10) async throws -> [Drama] {
        let extra: [(String, String)] = [
            ("query", keyword),
            ("tab_name", "feed"),
            ("search_source", "1"),
            ("offset", String(offset)),
            ("count", String(count)),
            ("use_correct", "0"),
        ]
        let json = try await call("GET", "/reading/bookapi/search/tab/v", extra: extra)
        let items = Self.findDramas(in: json)
        if items.isEmpty {
            throw HGError("搜索没有结果（上游可能要求先预热，或关键词无匹配）")
        }
        return items
    }

    // MARK: - 榜单（首页推荐）

    /// 首页推荐用的榜单。board: recommend / hot / new
    ///
    /// 走的是漫剧榜单 cell 接口，参数取自服务端实测值：
    /// cell_id 固定、tab_type=26、selected_items=comic_series_rank，
    /// 真正的榜由 sub_selected_items 决定。
    func rank(_ board: String = "recommend", limit: Int = 20) async throws -> [Drama] {
        let boardTags: [String: String] = [
            "recommend": "comic_series_hot_rank",
            "hot": "comic_series_hot_play",
            "new": "comic_series_new_rank",
        ]
        let sub = boardTags[board] ?? "comic_series_hot_rank"

        let extra: [(String, String)] = [
            ("cell_id", "7470092475068071998"),
            ("tab_type", "26"),
            ("client_req_type", "2"),
            ("client_template", "2"),
            ("screen_width_px", "1350"),
            ("selected_items", "comic_series_rank"),
            ("sub_selected_items", sub),
            // 上游按 session 走缓存，每次换一个能拿到最新榜
            ("session_uuid", UUID().uuidString.lowercased()),
        ]
        let json = try await call("GET", "/reading/bookapi/bookmall/cell/change/v", extra: extra)
        let items = Self.findRankDramas(in: json)
        if items.isEmpty {
            throw HGError("榜单没有返回内容（上游可能要求预热）")
        }
        return Array(items.prefix(max(1, limit)))
    }

    // MARK: - 分类浏览

    struct BrowsePage {
        let items: [Drama]
        let nextOffset: Int
        let hasMore: Bool
    }

    private static let landpagePath = "/reading/distribution/category/landpage/v"

    /// 分类浏览。分页靠上游的 next_offset，实测两页零重复。
    func browse(
        _ filter: BrowseFilter,
        offset: Int = 0,
        limit: Int = 18,
        shown: [String] = []
    ) async throws -> BrowsePage {
        let select: [String: Any] = [
            "genre": [filter.genre],
            "category_dim_theme": filter.theme.isEmpty ? [] : [filter.theme],
            "category_dim_role": filter.role.isEmpty ? [] : [filter.role],
            "category_dim_epoch": filter.epoch.isEmpty ? [] : [filter.epoch],
            "sort": [filter.sort],
            "gender": filter.gender.isEmpty ? [] : [filter.gender],
            "creation_status": [],
            "online_time": filter.days.isEmpty ? [] : [filter.days],
        ]
        let body: [String: Any] = [
            "filter_ids": shown.joined(separator: ","),
            "req_scene": filter.genre,
            "offset": offset,
            "need_selector_panel": false,
            "limit": limit,
            "select_items": select,
            "session_id": "",
            "req_type": "only_content",
            "client_req_type": 3,
        ]

        let json = try await call("POST", Self.landpagePath, body: body)
        let data = json["data"] as? [String: Any]
        let arr = (data?["video_data"] as? [Any]) ?? []

        var out: [Drama] = []
        var seen = Set<String>()
        for itAny in arr {
            guard let it = itAny as? [String: Any] else { continue }
            guard let drama = Self.drama(fromFeedRow: it) else { continue }
            guard !seen.contains(drama.id) else { continue }
            seen.insert(drama.id)
            out.append(drama)
        }

        let next = Self.intValue(data?["next_offset"]) ?? (offset + out.count)
        let hasMore = (data?["has_more"] as? Bool) ?? false
        return BrowsePage(items: out, nextOffset: next, hasMore: hasMore)
    }

    /// 实时筛选面板。7 个维度由上游按体裁动态返回，不写死在客户端。
    func filters(genre: String) async throws -> [FilterDimension] {
        let select: [String: Any] = [
            "genre": [genre],
            "category_dim_theme": [],
            "category_dim_role": [],
            "category_dim_epoch": [],
            "sort": [],
            "gender": [],
            "creation_status": [],
            "online_time": [],
        ]
        let body: [String: Any] = [
            "filter_ids": "",
            "req_scene": genre,
            "offset": 0,
            "need_selector_panel": true,
            "limit": 1,
            "select_items": select,
            "session_id": "",
            "req_type": "default",
            "client_req_type": 3,
        ]

        let json = try await call("POST", Self.landpagePath, body: body)
        let data = json["data"] as? [String: Any]
        let rows = (data?["selector_rows"] as? [Any]) ?? []

        var out: [FilterDimension] = []
        for rowAny in rows {
            guard let row = rowAny as? [String: Any] else { continue }
            let type = (row["type"] as? String) ?? ""
            guard !type.isEmpty else { continue }
            let name = (row["row_name"] as? String) ?? type

            var opts: [FilterOption] = []
            for itemAny in (row["items"] as? [Any]) ?? [] {
                guard let item = itemAny as? [String: Any] else { continue }
                let oid = (item["selector_item_id"] as? String) ?? ""
                if oid.isEmpty { continue }
                opts.append(FilterOption(id: oid, name: (item["show_name"] as? String) ?? oid))
            }
            if !opts.isEmpty {
                out.append(FilterDimension(id: type, name: name, options: opts))
            }
        }
        if out.isEmpty {
            throw HGError("筛选面板没有返回维度")
        }
        return out
    }

    /// landpage 列表里的一行 -> Drama
    static func drama(fromFeedRow it: [String: Any]) -> Drama? {
        guard let id = idString(it["series_id"]), !id.isEmpty else { return nil }
        let title = (it["title"] as? String) ?? ""
        if title.isEmpty { return nil }
        return Drama(
            id: id,
            title: title,
            cover: (it["cover"] as? String) ?? "",
            intro: (it["video_desc"] as? String) ?? "",
            episodeCount: intValue(it["episode_cnt"]) ?? 0,
            playCount: intValue(it["play_cnt"]) ?? 0
        )
    }

    // MARK: - 剧集

    /// 剧集列表：POST /novel/player/multi_video_detail/preload/v1
    func episodes(seriesId: String) async throws -> [Episode] {
        let biz: [String: Any] = [
            "detail_page_version": 0,
            "disable_digg_stat": false,
            // 抓包里的固定值，缺了上游可能不去重图片
            "image_shrink_datas_str": "W3siaW1hZ2VfdHlwZSI6MywiaW1hZ2Vfd2lkdGgiOjkwMCwic2hyaW5rX3R5cGUiOjN9LHsiaW1hZ2VfdHlwZSI6NCwiaW1hZ2Vfd2lkdGgiOjU0LCJzaHJpbmtfdHlwZSI6NH1d",
            "need_all_video_definition": false,
            "need_mp4_align": false,
            "screen_width_px": "900",
            "source": 7,
            "use_os_player": false,
            "use_server_dns": false,
        ]
        let body: [String: Any] = [
            "biz_param": biz,
            "dr_scene": "preload",
            "series_id": seriesId,
        ]
        let json = try await call("POST", "/novel/player/multi_video_detail/preload/v1", body: body)
        let list = Self.findEpisodeList(in: json)
        if list.isEmpty {
            throw HGError("上游未返回剧集列表（多为风控空 data）")
        }
        return list
    }

    // MARK: - 取流
    // 取流不在 Swift 侧做：它要「注册播放身份 + v5 签名 + gzip」，整套逻辑留在
    // runtime.js 的 app-source 里跑，Swift 只提供网络能力。
    // 见 Chain.playback(vid:)。

    /// 从 video_model 里挑一条能播的：优先 H.264，其次 HEVC；跳过 ByteVC2/VVC。

    // MARK: - 解析（按真实报文结构，不靠猜）
    //
    // 搜索：json.search_tabs[*].data[*] 是 cell。剧集类 cell 里
    //   video_data[0].series_id 是 string（精确），
    //   video_detail.series_id 是 number（超过 2^53 已被截断，不能用）。
    //   单条 UGC 视频没有 series_title / episode_cnt，要过滤掉。
    //
    // 剧集：video_list[*] 的集 id 字段名是 vid（不是 video_id），
    //   集号是 vid_index，而 title 字段装的是「整剧简介」不是集名。

    static func findDramas(in json: Any) -> [Drama] {
        guard let root = json as? [String: Any],
              let tabs = root["search_tabs"] as? [Any] else { return [] }

        var out: [Drama] = []
        var seen = Set<String>()

        for tabAny in tabs {
            guard let tab = tabAny as? [String: Any],
                  let cells = tab["data"] as? [Any] else { continue }
            for cellAny in cells {
                guard let cell = cellAny as? [String: Any],
                      let videos = cell["video_data"] as? [Any],
                      let first = videos.first as? [String: Any] else { continue }

                let detail = first["video_detail"] as? [String: Any]
                let seriesTitle = (detail?["series_title"] as? String) ?? ""
                let episodeCount = (detail?["episode_cnt"] as? Int)
                    ?? (first["episode_cnt"] as? Int) ?? 0

                // 没有剧名也没有集数，说明是单条 UGC 视频，不是短剧
                if seriesTitle.isEmpty && episodeCount == 0 { continue }

                guard let sid = (first["series_id"] as? String) ?? (cell["book_id"] as? String),
                      !sid.isEmpty, !seen.contains(sid) else { continue }

                let title = seriesTitle.isEmpty
                    ? ((first["title"] as? String) ?? (cell["raw_book_name"] as? String) ?? "")
                    : seriesTitle
                if title.isEmpty { continue }

                let cover = (detail?["series_cover"] as? String)
                    ?? (first["cover"] as? String) ?? ""
                let intro = (detail?["series_intro"] as? String) ?? ""
                let playCount = (detail?["series_play_cnt"] as? Int) ?? 0

                seen.insert(sid)
                out.append(Drama(id: sid, title: title, cover: cover, intro: intro,
                                 episodeCount: episodeCount, playCount: playCount))
            }
        }
        return out
    }

    /// 榜单：data.cell_view.cell_data[*].video_data 里就是剧。
    /// 结构与搜索不同，字段却一致（title / cover / episode_cnt / play_cnt）。
    static func findRankDramas(in json: Any) -> [Drama] {
        guard let root = json as? [String: Any],
              let data = root["data"] as? [String: Any],
              let view = data["cell_view"] as? [String: Any],
              let cells = view["cell_data"] as? [Any] else { return [] }

        var out: [Drama] = []
        var seen = Set<String>()

        for cellAny in cells {
            guard let cell = cellAny as? [String: Any] else { continue }

            // video_data 可能是数组也可能是对象，两种都见过
            var v: [String: Any]?
            if let arr = cell["video_data"] as? [Any] {
                v = arr.first as? [String: Any]
            } else if let obj = cell["video_data"] as? [String: Any] {
                v = obj
            }
            guard let item = v else { continue }

            // series_id 可能是字符串也可能是数字，都要接住（数字要防精度丢失）
            let sid = Self.idString(item["series_id"]) ?? Self.idString(item["book_id"])
            guard let id = sid, !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)

            let title = (item["title"] as? String) ?? ""
            if title.isEmpty { continue }

            out.append(Drama(
                id: id,
                title: title,
                cover: (item["cover"] as? String) ?? "",
                intro: (item["video_desc"] as? String) ?? "",
                episodeCount: Self.intValue(item["episode_cnt"]) ?? 0,
                playCount: Self.intValue(item["play_cnt"]) ?? 0
            ))
        }
        return out
    }

    /// 把 JSON 里的 id 统一成字符串。Int64 优先，避免 NSNumber 走 Double 丢精度。
    static func idString(_ value: Any?) -> String? {
        guard let value = value else { return nil }
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? Int64 { return String(n) }
        if let n = value as? Int { return String(n) }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    static func intValue(_ value: Any?) -> Int? {
        guard let value = value else { return nil }
        if let n = value as? Int { return n }
        if let n = value as? Int64 { return Int(n) }
        if let n = value as? Double { return Int(n) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    static func findEpisodeList(in json: Any) -> [Episode] {
        // 只认 data[series_id].video_data.video_list；找不到再退到全树搜索
        var raw: [Any] = []

        if let root = json as? [String: Any],
           let data = root["data"] as? [String: Any] {
            for (_, entry) in data {
                if let e = entry as? [String: Any],
                   let vd = e["video_data"] as? [String: Any],
                   let list = vd["video_list"] as? [Any], !list.isEmpty {
                    raw = list
                    break
                }
            }
        }

        if raw.isEmpty {
            var found: [Any]?
            func walk(_ node: Any, _ depth: Int) {
                if found != nil || depth > 10 { return }
                if let dict = node as? [String: Any] {
                    if let list = dict["video_list"] as? [Any], !list.isEmpty {
                        found = list
                        return
                    }
                    for (_, v) in dict { walk(v, depth + 1) }
                } else if let arr = node as? [Any] {
                    for v in arr { walk(v, depth + 1) }
                }
            }
            walk(json, 0)
            raw = found ?? []
        }

        var out: [Episode] = []
        for (i, item) in raw.enumerated() {
            guard let d = item as? [String: Any] else { continue }
            let vid = (d["vid"] as? String) ?? (d["video_id"] as? String) ?? ""
            if vid.isEmpty { continue }
            // vid_index 从 1 开始；缺失时按顺序补
            let index = (d["vid_index"] as? Int) ?? (d["episode"] as? Int) ?? (i + 1)
            let duration = (d["duration"] as? Int) ?? 0
            out.append(Episode(id: vid, index: max(0, index - 1),
                               title: "", duration: duration))
        }

        // 按集号排序，上游偶尔乱序
        out.sort { $0.index < $1.index }
        return out
    }

    static func findVideoModel(in json: Any) -> [String: Any]? {
        if let dict = json as? [String: Any] {
            if let data = dict["data"] as? [String: Any] {
                if let model = data["video_model"] as? [String: Any] { return model }
                if let modelString = data["video_model"] as? String,
                   let modelData = modelString.data(using: .utf8),
                   let model = try? JSONSerialization.jsonObject(with: modelData) as? [String: Any] {
                    return model
                }
                // v5 形态：data.1004[vid].video_model
                for (_, v) in data {
                    if let entry = v as? [String: Any], let model = entry["video_model"] as? [String: Any] {
                        return model
                    }
                }
            }
            if let model = dict["video_model"] as? [String: Any] { return model }
            for (_, v) in dict {
                if let found = findVideoModel(in: v) { return found }
            }
        } else if let arr = json as? [Any] {
            for v in arr {
                if let found = findVideoModel(in: v) { return found }
            }
        }
        return nil
    }

    /// 从 video_model 里挑一条能播的：优先 H.264，其次 HEVC；跳过 ByteVC2/VVC。
    static func pickStream(_ model: [String: Any]) -> (String, String, String)? {
        var spade = ""
        if let info = model["encrypt_info"] as? [String: Any] {
            spade = firstString(info, ["spade_a", "spadeA"]) ?? ""
        }
        if spade.isEmpty { spade = firstString(model, ["spade_a"]) ?? "" }

        let list = model["video_list"]
        var candidates: [[String: Any]] = []
        if let arr = list as? [Any] {
            for item in arr { if let d = item as? [String: Any] { candidates.append(d) } }
        } else if let map = list as? [String: Any] {
            for (_, item) in map { if let d = item as? [String: Any] { candidates.append(d) } }
        }

        func codecRank(_ c: String) -> Int {
            let lower = c.lowercased()
            if lower.contains("h264") || lower.contains("avc") { return 0 }
            if lower.contains("h265") || lower.contains("hevc") { return 1 }
            return 2
        }

        var best: (rank: Int, pixels: Int, url: String, codec: String)?
        for item in candidates {
            guard let url = firstString(item, ["main_url", "backup_url", "url", "play_url"]),
                  !url.isEmpty else { continue }
            let codec = firstString(item, ["codec", "codec_type", "format"]) ?? "h264"
            let w = firstInt(item, ["width", "video_width"]) ?? 0
            let h = firstInt(item, ["height", "video_height"]) ?? 0
            let rank = codecRank(codec)
            if rank >= 2 { continue }
            let pixels = w * h
            if let b = best {
                if rank < b.rank || (rank == b.rank && pixels > b.pixels) {
                    best = (rank, pixels, url, codec)
                }
            } else {
                best = (rank, pixels, url, codec)
            }
        }
        guard let b = best else { return nil }
        return (b.url, spade, b.codec)
    }

    // MARK: - 小工具

    static func firstString(_ dict: [String: Any], _ keys: [String]) -> String? {
        for k in keys {
            if let v = dict[k] as? String, !v.isEmpty { return v }
            if let v = dict[k] as? Int { return String(v) }
            if let v = dict[k] as? Int64 { return String(v) }
        }
        return nil
    }

    static func firstInt(_ dict: [String: Any], _ keys: [String]) -> Int? {
        for k in keys {
            if let v = dict[k] as? Int { return v }
            if let v = dict[k] as? String, let n = Int(v) { return n }
            if let v = dict[k] as? Double { return Int(v) }
        }
        return nil
    }
}
