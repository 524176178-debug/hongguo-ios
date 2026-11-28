import Foundation
import SwiftUI
import AVKit

@MainActor
final class AppStore: ObservableObject {
    @Published var query: String = ""
    @Published var results: [Drama] = []
    @Published var searching = false
    @Published var message: String?
    @Published var bootState: String = "初始化…"

    @Published var detail: Drama?
    @Published var episodes: [Episode] = []
    @Published var loadingEpisodes = false

    @Published var playStatus: String?
    @Published var playerItem: AVPlayerItem?

    private var tempFiles: [URL] = []

    init() {
        if Chain.shared.isReady {
            let st = Chain.shared.selfTest()
            let md5Ok = (st["md5Ok"] as? Bool) ?? false
            let sm3Ok = (st["sm3Ok"] as? Bool) ?? false
            bootState = md5Ok && sm3Ok ? "运行时就绪" : "运行时自检异常"
        } else {
            bootState = Chain.shared.bootError ?? "运行时未加载"
        }
    }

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

    func open(_ drama: Drama) async {
        detail = drama
        episodes = []
        loadingEpisodes = true
        message = nil
        defer { loadingEpisodes = false }
        do {
            episodes = try await Upstream.shared.episodes(seriesId: drama.id)
        } catch {
            message = error.localizedDescription
        }
    }

    /// 取流 → 下载 → 解密 → 交给播放器
    /// 取流走 runtime 里 app-source 的完整链路（注册播放身份 + v5 签名 + 选流）。
    func play(_ episode: Episode) async {
        playStatus = "正在取流…"
        do {
            let info = try await Chain.shared.playback(vid: episode.id)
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
            tempFiles.append(file)
            trimTempFiles()

            playStatus = nil
            playerItem = AVPlayerItem(url: file)
        } catch {
            playStatus = nil
            message = error.localizedDescription
        }
    }

    private func trimTempFiles() {
        while tempFiles.count > 4 {
            let old = tempFiles.removeFirst()
            try? FileManager.default.removeItem(at: old)
        }
    }
}

// MARK: - 界面

struct RootView: View {
    @StateObject private var store = AppStore()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("搜索剧名", text: $store.query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit { Task { await store.search() } }
                        Button {
                            Task { await store.search() }
                        } label: {
                            if store.searching {
                                ProgressView()
                            } else {
                                Image(systemName: "magnifyingglass")
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                } footer: {
                    Text(store.bootState).font(.caption2).foregroundStyle(.secondary)
                }

                if let message = store.message {
                    Section {
                        Text(message).font(.footnote).foregroundStyle(.orange)
                    }
                }

                Section("结果") {
                    ForEach(store.results) { drama in
                        NavigationLink {
                            DetailView(store: store, drama: drama)
                        } label: {
                            DramaRow(drama: drama)
                        }
                    }
                }
            }
            .navigationTitle("红果短剧")
        }
        .tint(.red)
    }
}

struct DramaRow: View {
    let drama: Drama

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: drama.cover)) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(Color.secondary.opacity(0.15))
            }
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

struct DetailView: View {
    @ObservedObject var store: AppStore
    let drama: Drama

    @State private var current: AVPlayerItem?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(drama.title).font(.headline)
                    if !drama.intro.isEmpty {
                        Text(drama.intro).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            if let status = store.playStatus {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(status).font(.footnote)
                    }
                }
            }

            Section("选集") {
                if store.loadingEpisodes {
                    HStack { ProgressView(); Text("加载中…").font(.footnote) }
                }
                ForEach(store.episodes) { ep in
                    Button {
                        Task { await store.play(ep) }
                    } label: {
                        HStack {
                            Text(ep.title.isEmpty ? "第 \(ep.index + 1) 集" : ep.title)
                                .font(.subheadline)
                            Spacer()
                            if ep.duration > 0 {
                                Text(Self.duration(ep.duration))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Image(systemName: "play.circle.fill").foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .navigationTitle(drama.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 只在换了剧时重新拉，避免关掉播放器就重复请求
            if store.detail?.id != drama.id || store.episodes.isEmpty {
                await store.open(drama)
            }
        }
        .sheet(item: Binding(
            get: { store.playerItem.map { PlayerBox(item: $0) } },
            set: { if $0 == nil { store.playerItem = nil } }
        )) { box in
            PlayerView(item: box.item)
        }
    }

    static func duration(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%d:%02d", m, s)
    }
}

struct PlayerBox: Identifiable {
    let item: AVPlayerItem
    var id: ObjectIdentifier { ObjectIdentifier(item) }
}

struct PlayerView: View {
    let item: AVPlayerItem
    @State private var player: AVPlayer
    @Environment(\.dismiss) private var dismiss

    init(item: AVPlayerItem) {
        self.item = item
        _player = State(initialValue: AVPlayer(playerItem: item))
    }

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea()
                .onAppear { player.play() }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") {
                            player.pause()
                            dismiss()
                        }
                    }
                }
        }
    }
}
