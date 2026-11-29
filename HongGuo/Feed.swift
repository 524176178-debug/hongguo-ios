import SwiftUI
import AVFoundation

/// 沉浸流：打开 App 就看，上下滑换剧，点进去追剧。
///
/// 秒切的来源是预取 —— 前 3 条在进流时就下好解密好，
/// 每条都是本地文件，滑动只是换一个 AVPlayerItem。
struct FeedScreen: View {
    @ObservedObject var store: AppStore
    @State private var index: Int = 0
    @State private var dragOffset: CGFloat = 0
    @State private var verticalDrag: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                if store.feedItems.isEmpty {
                    FeedPlaceholder(loading: store.feedLoading)
                } else {
                    // 渲染当前及前后各两条。窗口太窄时卡片会被销毁重建，
                    // 而 engine 是 @StateObject、随卡片一起没，
                    // 滑走再滑回来就要重新 load —— 期间就是黑的。
                    ZStack {
                        ForEach(Array(store.feedItems.enumerated()), id: \.element.id) { i, item in
                            if abs(i - index) <= 2 {
                                FeedCard(
                                    store: store,
                                    item: item,
                                    isActive: i == index
                                )
                                .frame(width: geo.size.width, height: geo.size.height)
                                .offset(y: CGFloat(i - index) * geo.size.height + dragOffset)
                            }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 10)
                            .onChanged { v in
                                let dy = v.translation.height
                                let last = store.feedItems.count - 1
                                if (index == 0 && dy > 0) || (index == last && dy < 0) {
                                    dragOffset = dy * 0.3
                                } else {
                                    dragOffset = dy
                                }
                            }
                            .onEnded { v in
                                let dy = v.predictedEndTranslation.height
                                let last = store.feedItems.count - 1
                                if dy < -80, index < last {
                                    index += 1
                                } else if dy > 80, index > 0 {
                                    index -= 1
                                }
                                withAnimation(.easeOut(duration: 0.24)) {
                                    dragOffset = 0
                                }
                            }
                    )
                }

                // 顶部标题条
                VStack {
                    HStack {
                        Text("红果短剧")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .shadow(radius: 4)
                        Spacer()
                        Button {
                            Task { await store.loadFeed(force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(.white)
                                .padding(10)
                                .background(.black.opacity(0.35), in: Circle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    Spacer()
                }
            }
        }
        .task {
            await store.loadFeed()
            // 首屏不会触发 onChange，必须主动通知一次，
            // 否则 index=0 这一条永远拿不到流式会话，只剩封面
            store.feedDidShow(index)
        }
        .onChange(of: index) { newValue in
            store.feedDidShow(newValue)
        }
    }
}

/// 单条：铺满屏幕的视频 + 底部信息 + 右侧动作
private struct FeedCard: View {
    @ObservedObject var store: AppStore
    let item: FeedItem
    let isActive: Bool

    @StateObject private var engine = SamplePlayer()
    /// 失败后允许有限次重试：滑回来仍是黑屏却不重试，等于这条永久坏掉
    @State private var loadAttempts = 0

    var body: some View {
        ZStack {
            if store.feedSession(item) != nil {
                SampleVideoSurface(layer: engine.layer)
                    .ignoresSafeArea()
            } else {
                // 还没准备好：先显示封面，不让屏幕空着
                RemoteImage(url: item.drama.cover)
                    .ignoresSafeArea()
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
            }

            // 点画面暂停/继续。必须放成独立的一层、且位于内容之下：
            // 之前挂在卡片根上的 onTapGesture 会抢掉「去追剧」按钮的点击，
            // 表现就是按钮点了完全没反应。
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture {
                    if engine.isPlaying { engine.pause() } else { engine.play() }
                }

            // 失败原因必须显示在最外层：会话建好但解码参数解析失败时，
            // 画面只是一片黑，没有这行字根本看不出问题出在哪
            if isActive, let err = engine.failed ?? store.feedErrors[item.drama.id] ?? store.lastStreamError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                .allowsHitTesting(false)
            }

            // 音频没接上时的定位信息：小字放在角落，不挡画面
            if isActive, let note = engine.audioNote {
                VStack {
                    Spacer()
                    Text("🔇 \(note)")
                        .font(.system(size: 10))
                        .foregroundStyle(.yellow.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 120)
                }
                .allowsHitTesting(false)
            }

            LinearGradient(
                colors: [.clear, .clear, .black.opacity(0.75)],
                startPoint: .center,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack {
                Spacer()
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.drama.title)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            Text("共 \(item.drama.episodeCount) 集")
                            Text("·")
                            Text("第 1 集")
                        }
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))

                        Button {
                            store.openFromFeed(item)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "play.fill")
                                Text("去追剧")
                            }
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(Color.red, in: Capsule())
                        }
                        .padding(.top, 4)
                    }
                    Spacer()
                    VStack(spacing: 18) {
                        FeedAction(icon: "heart.fill", label: "收藏") {
                            store.toggleFavorite(item.drama)
                        }
                        FeedAction(icon: "arrow.up.arrow.down", label: "换剧") {
                            // 提示用法，不占空间
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 28)
            }
        }
        .onAppear { activate() }
        .onDisappear { engine.pause() }
        .onChange(of: isActive) { active in
            if active { activate() } else { engine.pause() }
        }
        // 只关心「自己这条」的会话好了没有。
        // 以前监听 feedSessions.count：别的条建好也会触发本卡重来一次，
        // 8 条陆续建好就是 8 次无意义的重载。
        .onChange(of: store.feedSession(item) != nil) { ready in
            if ready { activate() }
        }
    }

    private func activate() {
        guard isActive else { return }
        guard let session = store.feedSession(item) else { return }
        if engine.duration > 0 {
            engine.play()
            return
        }
        // 正在后台解析的那一次还没出结果，别再来一次。
        // 少了这一行：feedSessions 每建好一条就 onChange 触发一次 activate，
        // 8 条陆续建好就是 8 次重入，每次 load() 都把 generation 加一，
        // 于是前 7 次解析结果全被自己作废 —— 最后一片黑。
        guard !engine.isLoading else { return }
        if engine.failed != nil {
            guard loadAttempts < 3 else { return }
            loadAttempts += 1
        }
        engine.load(session: session, startAt: 0)
    }
}

private struct FeedAction: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.35), in: Circle())
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
    }
}

private struct FeedPlaceholder: View {
    let loading: Bool
    var body: some View {
        VStack(spacing: 14) {
            if loading {
                ProgressView().tint(.white)
                Text("正在准备…")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
            } else {
                Image(systemName: "play.rectangle")
                    .font(.system(size: 44))
                    .foregroundStyle(.white.opacity(0.4))
                Text("下拉或点右上角刷新")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
    }
}
