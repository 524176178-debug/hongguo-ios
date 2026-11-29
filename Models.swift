import Foundation

// MARK: - 体裁

/// 三种内容体裁。上游用两个字段表示：
/// req_scene 决定场景，select_items.genre 决定内容池。
enum Genre: String, CaseIterable, Identifiable {
    case shortPlay = "short_play"
    case comicSeries = "comic_series"
    case aiSeries = "ai_series"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shortPlay: return "真人剧"
        case .comicSeries: return "漫剧"
        case .aiSeries: return "AI剧"
        }
    }
}

// MARK: - 筛选

struct FilterOption: Identifiable, Hashable {
    let id: String      // selector_item_id，例如 cate_36 / days_7 / hot_score
    let name: String    // show_name，例如 重生 / 7天内上新 / 最高热度
}

/// 一个筛选维度。上游 panel 会返回 7 个：
/// genre / category_dim_theme / category_dim_role / category_dim_epoch
/// / sort / gender / online_time
struct FilterDimension: Identifiable, Hashable {
    let id: String          // type 字段，正好是我们拼请求时要的键名
    let name: String        // row_name，例如「全部主题」
    let options: [FilterOption]

    /// 去掉「全部」前缀，用在界面上更短
    var shortName: String {
        name.replacingOccurrences(of: "全部", with: "")
    }
}

/// 分类页当前的筛选条件。空字符串表示「不限」。
struct BrowseFilter: Equatable {
    var genre: String = Genre.shortPlay.rawValue
    var theme: String = ""
    var role: String = ""
    var epoch: String = ""
    var sort: String = "online_time"
    var gender: String = ""
    var days: String = ""

    /// 除体裁和排序外，是否还有额外的筛选
    var hasExtraSelection: Bool {
        !theme.isEmpty || !role.isEmpty || !epoch.isEmpty || !gender.isEmpty || !days.isEmpty
    }

    /// 已选项数量，用于徽标
    var activeCount: Int {
        var n = 0
        if !theme.isEmpty { n += 1 }
        if !role.isEmpty { n += 1 }
        if !epoch.isEmpty { n += 1 }
        if !gender.isEmpty { n += 1 }
        if !days.isEmpty { n += 1 }
        return n
    }
}

// MARK: - 历史

/// 一条观看记录。position 是秒，用来「继续观看」。
struct HistoryEntry: Codable, Identifiable, Hashable {
    var id: String { "\(dramaId)-\(episodeIndex)" }
    let dramaId: String
    var dramaTitle: String
    var cover: String
    var episodeIndex: Int
    var episodeId: String
    var position: Double
    var duration: Double
    var updatedAt: Date

    /// 看过的比例
    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }

    var positionText: String {
        Self.timeText(position)
    }

    static func timeText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}

// MARK: - 清晰度

struct QualityOption: Identifiable, Hashable {
    let id: String
    let name: String

    /// 上游 pickStream 认的档位。best 让它自己挑最高的。
    static let all: [QualityOption] = [
        QualityOption(id: "best", name: "自动"),
        QualityOption(id: "1080p", name: "1080P"),
        QualityOption(id: "720p", name: "720P"),
        QualityOption(id: "540p", name: "540P"),
        QualityOption(id: "480p", name: "480P"),
    ]

    static func name(for id: String) -> String {
        all.first { $0.id == id }?.name ?? id
    }
}

// MARK: - 播放

/// 播放器要展示的一集。
/// id 固定为常量：fullScreenCover(item:) 靠它判断要不要重建。
/// 换集时只改内容，播放器不重建，连播才不会闪一下。
struct PlayTarget: Identifiable, Equatable {
    var id: String { "player" }
    let dramaId: String
    let dramaTitle: String
    let cover: String
    let episodeId: String
    let episodeIndex: Int
    let episodeCount: Int
    let file: URL
    let quality: String
    let definition: String
}

/// 沉浸流里的一条：某部剧的第 1 集
struct FeedItem: Identifiable, Equatable {
    let drama: Drama
    let episode: Episode
    var id: String { drama.id }
}
