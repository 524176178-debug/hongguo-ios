import SwiftUI
import AVKit

// MARK: - 根

struct RootView: View {
    @StateObject private var store = AppStore()
    /// 上次退出（多半是闪退）停在哪个节点
    @State private var crashStage: String?

    var body: some View {
        TabView {
            FeedScreen(store: store)
                .tabItem { Label("推荐", systemImage: "flame.fill") }
            BrowseTab(store: store)
                .tabItem { Label("分类", systemImage: "square.grid.2x2.fill") }
            SearchTab(store: store)
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            MineTab(store: store)
                .tabItem { Label("我的", systemImage: "person.fill") }
        }
        .tint(.red)
        .fullScreenCover(item: $store.playTarget) { _ in
            PlayerScreen(store: store)
        }
        .overlay(alignment: .top) {
            if let stage = crashStage {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.white)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("上次播放中途退出了").font(.caption.weight(.semibold))
                        Text(stage).font(.caption2).lineLimit(3)
                    }
                    .foregroundStyle(.white)
                    Spacer(minLength: 0)
                    Button("知道了") {
                        DebugTrace.clear()
                        crashStage = nil
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                }
                .padding(10)
                .background(Color.red.opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 14)
                .padding(.top, 6)
            }
        }
        .onAppear {
            if let stage = DebugTrace.last() { crashStage = stage }
        }
    }
}

// MARK: - 推荐

struct HomeTab: View {
    @ObservedObject var store: AppStore

    private let boards: [(String, String)] = [
        ("hot", "热门"), ("recommend", "推荐"), ("new", "新剧"),
    ]

    var body: some View {
        NavigationStack {
            List {
                if let entry = store.history.first {
                    Section("继续观看") {
                        Button {
                            Task { await store.resume(entry) }
                        } label: {
                            HStack(spacing: 12) {
                                RemoteImage(url: entry.cover)
                                    .frame(width: 62, height: 82)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.dramaTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text("看到第 \(entry.episodeIndex + 1) 集 · \(entry.positionText)")
                                        .font(.caption2).foregroundStyle(.secondary)
                                    ProgressView(value: entry.progress).tint(.red)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "play.circle.fill")
                                    .font(.title2).foregroundStyle(.red)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    Picker("榜单", selection: Binding(
                        get: { store.homeBoard },
                        set: { b in Task { await store.switchBoard(b) } }
                    )) {
                        ForEach(boards, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .pickerStyle(.segmented)
                }

                if let message = store.message, store.homeDramas.isEmpty {
                    Section { Text(message).font(.footnote).foregroundStyle(.orange) }
                }

                if store.loadingHome && store.homeDramas.isEmpty {
                    Section { HStack(spacing: 10) { ProgressView(); Text("正在取榜单…").font(.footnote) } }
                } else {
                    Section {
                        ForEach(Array(store.homeDramas.enumerated()), id: \.element.id) { idx, drama in
                            NavigationLink {
                                DetailView(store: store, drama: drama)
                            } label: {
                                DramaRow(drama: drama, rank: idx + 1)
                            }
                        }
                    }
                }
            }
            .navigationTitle("红果短剧")
            .refreshable { await store.loadHome(force: true) }
            .task { await store.loadHome() }
        }
    }
}

// MARK: - 分类

struct BrowseTab: View {
    @ObservedObject var store: AppStore
    @State private var showFilterSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Picker("体裁", selection: Binding(
                        get: { store.genre },
                        set: { g in Task { await store.switchGenre(g) } }
                    )) {
                        ForEach(Genre.allCases) { g in
                            Text(g.title).tag(g)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    filterChips

                    LazyVStack(spacing: 0) {
                        ForEach(store.browseItems) { drama in
                            NavigationLink {
                                DetailView(store: store, drama: drama)
                            } label: {
                                DramaRow(drama: drama, rank: 0)
                                    .padding(.horizontal, 16)
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 90)
                        }

                        if store.loadingMore {
                            ProgressView().padding(20)
                        } else if store.hasMoreItems {
                            Button("加载更多") {
                                Task { await store.loadBrowse(reset: false) }
                            }
                            .font(.footnote)
                            .padding(20)
                        } else if !store.browseItems.isEmpty {
                            Text("没有更多了").font(.caption2).foregroundStyle(.tertiary).padding(20)
                        }
                    }
                }
                .padding(.vertical, 8)
            }
            .navigationTitle("分类")
            .refreshable { await store.loadBrowse(reset: true) }
            .task {
                await store.loadFilters()
                if store.browseItems.isEmpty { await store.loadBrowse(reset: true) }
            }
            .overlay {
                if store.loadingBrowse && store.browseItems.isEmpty {
                    ProgressView("正在取片单…")
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showFilterSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                            if store.filter.activeCount > 0 {
                                Text("\(store.filter.activeCount)")
                                    .font(.caption2.weight(.bold))
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showFilterSheet) {
                FilterSheet(store: store)
            }
        }
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.dimensions) { dim in
                    filterChip(for: dim)
                }
                if store.filter.activeCount > 0 {
                    Button {
                        Task { await store.clearFilters() }
                    } label: {
                        Text("清空").font(.caption)
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func filterChip(for dim: FilterDimension) -> some View {
        let value = store.selectedValue(dim.id)
        let label = optionName(dim: dim, id: value) ?? dim.shortName
        return Button {
            showFilterSheet = true
        } label: {
            HStack(spacing: 3) {
                Text(label).font(.caption)
                Image(systemName: "chevron.down").font(.system(size: 8))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                value.isEmpty ? Color.secondary.opacity(0.12) : Color.red.opacity(0.15),
                in: Capsule()
            )
            .foregroundStyle(value.isEmpty ? Color.primary : Color.red)
        }
        .buttonStyle(.plain)
    }

    private func optionName(dim: FilterDimension, id: String) -> String? {
        guard !id.isEmpty else { return nil }
        return dim.options.first { $0.id == id }?.name
    }
}

// MARK: - 筛选面板

struct FilterSheet: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.dimensions) { dim in
                    Section(dim.shortName) {
                        FlexibleChips(
                            options: dim.options,
                            selected: store.selectedValue(dim.id)
                        ) { optionId in
                            Task { await store.select(dim.id, optionId: optionId) }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空") {
                        Task { await store.clearFilters() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .overlay {
                if store.loadingFilters {
                    ProgressView()
                }
            }
        }
    }
}

/// 自动换行的标签组
struct FlexibleChips: View {
    let options: [FilterOption]
    let selected: String
    let onTap: (String) -> Void

    private let columns = [GridItem(.adaptive(minimum: 72), spacing: 8)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(options) { opt in
                chip(for: opt)
            }
        }
    }

    private func chip(for opt: FilterOption) -> some View {
        let active = opt.id == selected
        return Button {
            onTap(opt.id)
        } label: {
            Text(opt.name)
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(
                    active ? Color.red.opacity(0.15) : Color.secondary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .foregroundStyle(active ? Color.red : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 搜索

struct SearchTab: View {
    @ObservedObject var store: AppStore

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索剧名", text: $store.query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { Task { await store.search() } }
                        if store.searching { ProgressView() }
                    }
                } footer: {
                    Text(store.bootState).font(.caption2)
                }

                if let message = store.message {
                    Section { Text(message).font(.footnote).foregroundStyle(.orange) }
                }

                if !store.results.isEmpty {
                    Section("结果 \(store.results.count) 部") {
                        ForEach(store.results) { drama in
                            NavigationLink {
                                DetailView(store: store, drama: drama)
                            } label: {
                                DramaRow(drama: drama, rank: 0)
                            }
                        }
                    }
                }
            }
            .navigationTitle("搜索")
        }
    }
}

// MARK: - 我的

struct MineTab: View {
    @ObservedObject var store: AppStore
    @State private var segmented = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("", selection: $segmented) {
                        Text("收藏 \(store.favorites.count)").tag(0)
                        Text("历史 \(store.history.count)").tag(1)
                    }
                    .pickerStyle(.segmented)
                }

                if segmented == 0 {
                    if store.favorites.isEmpty {
                        Section {
                            EmptyHint(icon: "heart", title: "还没有收藏",
                                      detail: "在剧集详情页点右上角的心形")
                        }
                    } else {
                        Section {
                            ForEach(store.favorites) { drama in
                                NavigationLink {
                                    DetailView(store: store, drama: drama)
                                } label: {
                                    DramaRow(drama: drama, rank: 0)
                                }
                            }
                            .onDelete { idx in
                                for i in idx { store.toggleFavorite(store.favorites[i]) }
                            }
                        }
                    }
                } else {
                    if store.history.isEmpty {
                        Section {
                            EmptyHint(icon: "clock", title: "还没有观看记录",
                                      detail: "播过的剧会自动记在这里，下次接着看")
                        }
                    } else {
                        Section {
                            ForEach(store.history) { entry in
                                Button {
                                    Task { await store.resume(entry) }
                                } label: {
                                    HistoryRow(entry: entry)
                                }
                                .buttonStyle(.plain)
                            }
                            .onDelete { idx in
                                for i in idx {
                                    let e = store.history[i]
                                    store.removeHistory(dramaId: e.dramaId)
                                }
                            }
                        }
                        Section {
                            Button("清空全部记录", role: .destructive) {
                                store.clearHistory()
                            }
                        }
                    }
                }
            }
            .navigationTitle("我的")
        }
    }
}

struct EmptyHint: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(.tertiary)
            Text(title).font(.footnote).foregroundStyle(.secondary)
            Text(detail).font(.caption2).foregroundStyle(.tertiary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage(url: entry.cover)
                .frame(width: 62, height: 82)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.dramaTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("第 \(entry.episodeIndex + 1) 集 · \(entry.positionText)")
                    .font(.caption2).foregroundStyle(.secondary)
                ProgressView(value: entry.progress).tint(.red)
                Text(relativeTime(entry.updatedAt)).font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(.red)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func relativeTime(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - 详情

struct DetailView: View {
    @ObservedObject var store: AppStore
    let drama: Drama

    private let columns = [GridItem(.adaptive(minimum: 58), spacing: 10)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header

                if let message = store.message {
                    Text(message).font(.footnote).foregroundStyle(.orange).padding(.horizontal, 16)
                }

                if let status = store.playStatus {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(status).font(.footnote)
                    }
                    .padding(.horizontal, 16)
                }

                if let entry = store.history(for: drama.id) {
                    Button {
                        Task { await store.resume(entry) }
                    } label: {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("继续看第 \(entry.episodeIndex + 1) 集 · \(entry.positionText)")
                            Spacer()
                            Text("\(Int(entry.progress * 100))%").monospacedDigit()
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(12)
                        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                }

                Toggle("自动连播", isOn: $store.autoNext)
                    .padding(.horizontal, 16)

                if store.loadingEpisodes {
                    HStack(spacing: 8) { ProgressView(); Text("加载选集…").font(.footnote) }
                        .padding(.horizontal, 16)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("选集 · 共 \(store.episodes.count) 集")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(Array(store.episodes.enumerated()), id: \.element.id) { index, ep in
                                Button {
                                    Task {
                                        await store.open(drama)
                                        store.playEpisode(at: index)
                                    }
                                } label: {
                                    Text("\(ep.index + 1)")
                                        .font(.subheadline.monospacedDigit())
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        .background(Color.secondary.opacity(0.12),
                                                    in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            .padding(.vertical, 12)
        }
        .navigationTitle(drama.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    store.toggleFavorite(drama)
                } label: {
                    Image(systemName: store.isFavorite(drama) ? "heart.fill" : "heart")
                        .foregroundStyle(store.isFavorite(drama) ? .red : .secondary)
                }
            }
        }
        .task {
            if store.detail?.id != drama.id || store.episodes.isEmpty {
                await store.open(drama)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteImage(url: drama.cover)
                .frame(width: 108, height: 144)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 6) {
                Text(drama.title).font(.headline).lineLimit(2)
                if drama.episodeCount > 0 || drama.playCount > 0 {
                    HStack(spacing: 8) {
                        if drama.episodeCount > 0 {
                            Text("共 \(drama.episodeCount) 集")
                        }
                        if drama.playCount > 0 {
                            Text(DramaRow.playText(drama.playCount))
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                if !drama.intro.isEmpty {
                    Text(drama.intro)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }
}

// MARK: - 通用组件

struct RemoteImage: View {
    let url: String

    var body: some View {
        AsyncImage(url: URL(string: url)) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            Rectangle().fill(Color.secondary.opacity(0.15))
        }
    }
}

struct DramaRow: View {
    let drama: Drama
    let rank: Int

    var body: some View {
        HStack(spacing: 12) {
            if rank > 0 {
                Text("\(rank)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(rank <= 3 ? Color.red : Color.secondary)
                    .frame(width: 20)
            }

            RemoteImage(url: drama.cover)
                .frame(width: 62, height: 82)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(drama.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                HStack(spacing: 6) {
                    if drama.episodeCount > 0 {
                        Text("共 \(drama.episodeCount) 集")
                    }
                    if drama.playCount > 0 {
                        Text(Self.playText(drama.playCount))
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
                if !drama.intro.isEmpty {
                    Text(drama.intro).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    static func playText(_ n: Int) -> String {
        if n >= 100_000_000 { return String(format: "%.1f 亿播放", Double(n) / 100_000_000) }
        if n >= 10_000 { return String(format: "%.1f 万播放", Double(n) / 10_000) }
        return "\(n) 播放"
    }
}
