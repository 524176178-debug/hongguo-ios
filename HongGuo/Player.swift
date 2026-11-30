import SwiftUI
import AVKit
import MediaPlayer
import Combine

// MARK: - 播放内核

/// 包一层 AVPlayer：进度、缓冲、速率、播完回调。
/// 所有属性只在主线程读写；回调统一 hop 回主 actor 再执行。
@MainActor
final class PlayerEngine: ObservableObject {
    let player = AVPlayer()

    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var buffered: Double = 0
    @Published var rate: Float = 1.0
    @Published var failed: String?

    /// 流式会话要一直被持有，否则加载器被释放，播放立刻失败
    private var streamSession: StreamSession?

    var onEnd: (() -> Void)?
    var onTick: ((Double, Double) -> Void)?

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusCancel: AnyCancellable?

    init() {
        player.actionAtItemEnd = .pause
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        // 关键：默认 true 时 AVPlayer 会攒够缓冲才起播，
        // 关掉之后头部一到就出画面，切集不再有「等一秒黑屏」
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause

        // queue 传 .main，回调里再 hop 一次，避免跨 actor 直接访问
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self = self else { return }
                let secs = time.seconds
                if secs.isFinite { self.position = secs }
                if let item = self.player.currentItem {
                    let total = item.duration.seconds
                    if total.isFinite, total > 0 { self.duration = total }
                    if let range = item.loadedTimeRanges.last?.timeRangeValue {
                        let end = (range.start + range.duration).seconds
                        if end.isFinite { self.buffered = end }
                    }
                }
                self.onTick?(self.position, self.duration)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self = self,
                      let item = note.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                self.isPlaying = false
                self.onEnd?()
            }
        }
    }

    func teardown() {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let end = endObserver {
            NotificationCenter.default.removeObserver(end)
            endObserver = nil
        }
        statusCancel?.cancel()
        statusCancel = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        streamSession?.tearDown()
        streamSession = nil
    }

    /// 流式播放：AVPlayer 从资源加载器现取现解，不必等整集下载完
    func loadStream(_ session: StreamSession, startAt: Double, autoplay: Bool) {
        // 同一个会话已经在播/已装载：不重建 AVPlayerItem，
        // 重建会重新解析 moov、重新等首帧，白白丢掉一两百毫秒
        if streamSession?.vid == session.vid,
           let item = player.currentItem,
           item.status == .readyToPlay {
            streamSession = session
            if autoplay { player.play() }
            return
        }

        streamSession = session
        let item = AVPlayerItem(asset: session.asset)
        // 0 表示只要有数据就播，不等预缓冲
        item.preferredForwardBufferDuration = 0
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        player.replaceCurrentItem(with: item)
        duration = 0
        position = 0
        buffered = 0
        failed = nil

        statusCancel?.cancel()
        statusCancel = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                Task { @MainActor in
                    guard let self = self else { return }
                    switch status {
                    case .readyToPlay:
                        if startAt > 0.5 {
                            self.player.seek(
                                to: CMTime(seconds: startAt, preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero
                            )
                        }
                        if autoplay { self.play() }
                    case .failed:
                        self.failed = item.error?.localizedDescription ?? "播放失败"
                    default:
                        break
                    }
                }
            }
    }

    func load(url: URL, startAt: Double, autoplay: Bool) {
        streamSession?.tearDown()
        streamSession = nil
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        duration = 0
        position = 0
        buffered = 0
        failed = nil

        statusCancel?.cancel()
        statusCancel = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                Task { @MainActor in
                    guard let self = self else { return }
                    switch status {
                    case .readyToPlay:
                        if startAt > 0.5 {
                            self.player.seek(
                                to: CMTime(seconds: startAt, preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero
                            )
                        }
                        if autoplay { self.play() }
                    case .failed:
                        self.failed = item.error?.localizedDescription ?? "播放失败"
                    default:
                        break
                    }
                }
            }
    }

    func play() {
        player.play()
        player.rate = rate
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func setRate(_ r: Float) {
        rate = r
        if isPlaying { player.rate = r }
    }

    func seek(to seconds: Double) {
        let upper = duration > 0 ? duration : seconds
        let clamped = max(0, min(seconds, upper))
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        )
        position = clamped
    }

    func skip(_ delta: Double) {
        seek(to: position + delta)
    }
}

// MARK: - 画面

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer
    var onLayerReady: ((AVPlayerLayer) -> Void)? = nil

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        if let cb = onLayerReady {
            DispatchQueue.main.async { cb(view.playerLayer) }
        }
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        if let cb = onLayerReady {
            DispatchQueue.main.async { cb(uiView.playerLayer) }
        }
    }
}

// MARK: - 画中画

@MainActor
final class PiPBox: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var active = false
    private var controller: AVPictureInPictureController?

    var available: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func attach(_ layer: AVPlayerLayer) {
        guard available else { return }
        if controller != nil { return }
        let c = AVPictureInPictureController(playerLayer: layer)
        c?.delegate = self
        controller = c
    }

    func toggle() {
        guard let c = controller else { return }
        if c.isPictureInPictureActive {
            c.stopPictureInPicture()
        } else {
            c.startPictureInPicture()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.active = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.active = false }
    }
}

// MARK: - 播放器界面

struct PlayerScreen: View {
    @ObservedObject var store: AppStore
    @StateObject private var engine = SamplePlayer()
    @StateObject private var pip = PiPBox()

    @Environment(\.dismiss) private var dismiss

    @State private var showControls = true
    @State private var showEpisodes = false
    @State private var showSpeed = false
    @State private var showQuality = false
    @State private var hideTask: Task<Void, Never>?
    /// addTarget 会累积：onAppear 多触发一次，一次「下一集」就会连跳好几集
    @State private var commandsBound = false

    // 手势
    @State private var dragMode: DragMode = .none
    @State private var dragStartValue: Double = 0
    @State private var dragPreview: Double = 0
    @State private var hudText: String?
    @State private var hudIcon: String?

    private enum DragMode { case none, seek, volume, episode }
    /// 按住左边触发的 2 倍速
    @State private var holding2x = false
    @State private var holdPrevRate: Float = 1

    private var target: PlayTarget? { store.playTarget }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            SampleVideoSurface(layer: engine.layer)
                .ignoresSafeArea()

            gestureLayer

            speedHoldLayer

            if let text = hudText {
                hud(text)
            }

            if showControls {
                controls.transition(.opacity)
            }

            if let failed = engine.failed {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle)
                    Text(failed).font(.footnote).multilineTextAlignment(.center)
                    Button("返回") { dismiss() }.buttonStyle(.borderedProminent)
                }
                .foregroundStyle(.white)
                .padding(24)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            bindCommands()
            attachCurrent()
            scheduleHide()
        }
        .onDisappear {
            // 正常退出：清掉崩溃路标。如果是闪退而不是从这里退出，
            // 路标会留着，下次启动首页就能看到
            DebugTrace.clear()
            saveProgress()
            engine.teardown()
            clearRemoteCommands()
            // 必须清掉，否则关掉播放器后再点播放不会重新弹出
            store.playTarget = nil
        }
        .onReceive(store.$playTarget) { _ in attachCurrent() }
        .sheet(isPresented: $showEpisodes) {
            EpisodePicker(store: store) { index in
                showEpisodes = false
                store.playEpisode(at: index)
            }
        }
        .confirmationDialog("清晰度", isPresented: $showQuality, titleVisibility: .visible) {
            ForEach(QualityOption.all) { q in
                Button(q.name) {
                    Task { await store.changeQuality(q.id) }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("播放速度", isPresented: $showSpeed, titleVisibility: .visible) {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                Button(speedLabel(r)) { engine.setRate(Float(r)) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func speedLabel(_ r: Double) -> String {
        if r == 1.0 { return "1x（正常）" }
        return "\(r)x"
    }

    // MARK: 手势层

    /// 左侧按住 = 2 倍速，松开回原速。
    /// 单独一层盖在手势层上面：左边的触摸在这里就被吃掉，
    /// 不会再落到下面的拖动/点按手势上。
    private var speedHoldLayer: some View {
        GeometryReader { geo in
            Color.clear
                .frame(width: geo.size.width * 0.3)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !holding2x, engine.isPlaying else { return }
                            holding2x = true
                            holdPrevRate = engine.rate
                            engine.setRate(2)
                            hudIcon = "forward.fill"
                            hudText = "2 倍速"
                        }
                        .onEnded { _ in
                            guard holding2x else { return }
                            holding2x = false
                            engine.setRate(holdPrevRate)
                            hudText = nil
                            hudIcon = nil
                        }
                )
        }
    }

    private var gestureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            let width = geo.size.width
                            let height = max(1, Double(geo.size.height))
                            let edge = width * 0.16

                            if dragMode == .none {
                                let x = value.startLocation.x
                                // 左边 30% 是按住 2 倍速区，单独一层盖在上面接管，
                                // 这里不再处理左边：右边调音量，中间滑动切集/拖进度
                                if x > width - edge {
                                    dragMode = .volume
                                    dragStartValue = Double(AVAudioSession.sharedInstance().outputVolume)
                                } else {
                                    // 中间区域按主方向分流：竖着滑切集（抖音式），横着滑拖进度
                                    let adx = abs(value.translation.width)
                                    let ady = abs(value.translation.height)
                                    if ady > adx * 1.15 {
                                        dragMode = .episode
                                    } else {
                                        dragMode = .seek
                                        dragStartValue = engine.position
                                    }
                                }
                                showControls = false
                            }

                            let dy = Double(value.translation.height)
                            let dx = Double(value.translation.width)

                            switch dragMode {
                            case .volume:
                                let v = max(0, min(1, dragStartValue - dy / height))
                                setSystemVolume(Float(v))
                                hudText = "音量 \(Int(v * 100))%"
                                hudIcon = "speaker.wave.2.fill"
                            case .seek:
                                let span = engine.duration > 0 ? engine.duration : 600
                                let delta = dx / Double(width) * span
                                dragPreview = max(0, min(span, dragStartValue + delta))
                                hudText = "\(HistoryEntry.timeText(dragPreview)) / \(HistoryEntry.timeText(engine.duration))"
                                hudIcon = delta >= 0 ? "goforward" : "gobackward"
                            case .episode:
                                let idx = (store.playTarget?.episodeIndex ?? 0) + 1
                                if dy < -12 {
                                    hudText = "下一集 \(min(idx + 1, store.episodes.count))"
                                    hudIcon = "chevron.up"
                                } else if dy > 12 {
                                    hudText = "上一集 \(max(idx - 1, 1))"
                                    hudIcon = "chevron.down"
                                } else {
                                    hudText = nil
                                    hudIcon = nil
                                }
                            case .none:
                                break
                            }
                        }
                        .onEnded { value in
                            switch dragMode {
                            case .seek:
                                engine.seek(to: dragPreview)
                            case .episode:
                                // 用预测位移，甩一下就切，手感更接近短视频
                                let dy = Double(value.predictedEndTranslation.height)
                                if dy < -70 {
                                    store.playNext()
                                } else if dy > 70 {
                                    store.playPrevious()
                                }
                            default:
                                break
                            }
                            dragMode = .none
                            hudText = nil
                            hudIcon = nil
                            scheduleHide()
                        }
                )
                .onTapGesture(count: 2) {
                    engine.toggle()
                    showControls = true
                    scheduleHide()
                }
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showControls.toggle()
                    }
                    if showControls { scheduleHide() }
                }
        }
    }

    // MARK: 控制层

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button {
                    saveProgress()
                    dismiss()
                } label: {
                    // 点击区必须撑到 44×44：原来只有一个 20pt 图标，
                    // 手指点在图标边缘就落到下面的手势层，被当成「单击切换控制层」，
                    // 于是点了跟没点一样。contentShape 保证整块都吃点击。
                    Image(systemName: "chevron.left")
                        .font(.title3.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .background(.black.opacity(0.28), in: Circle())
                }
                .buttonStyle(.plain)
                .zIndex(2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(target?.dramaTitle ?? "")
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("第 \((target?.episodeIndex ?? 0) + 1) 集 / 共 \(target?.episodeCount ?? 0) 集")
                        .font(.caption2).foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
                if pip.available {
                    Button { pip.toggle() } label: {
                        Image(systemName: "pip.enter").font(.title3)
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Spacer()

            VStack(spacing: 10) {
                Slider(
                    value: Binding(
                        get: { engine.position },
                        set: { engine.seek(to: $0) }
                    ),
                    in: 0...max(engine.duration, 1)
                )
                .tint(.red)

                HStack(spacing: 16) {
                    Text("\(HistoryEntry.timeText(engine.position)) / \(HistoryEntry.timeText(engine.duration))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))

                    Spacer()

                    Button { engine.skip(-10) } label: {
                        Image(systemName: "gobackward.10")
                    }
                    Button { engine.toggle() } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                    }
                    Button { engine.skip(10) } label: {
                        Image(systemName: "goforward.10")
                    }

                    Spacer()

                    Button { showSpeed = true } label: {
                        Text(speedBadge).font(.caption.weight(.semibold))
                    }
                    Button { showQuality = true } label: {
                        Text(QualityOption.name(for: store.quality)).font(.caption.weight(.semibold))
                    }
                    Button { showEpisodes = true } label: {
                        Image(systemName: "list.bullet")
                    }
                    Button { store.playNext() } label: {
                        Image(systemName: "forward.end.fill")
                    }
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.7)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }

    private var speedBadge: String {
        engine.rate == 1.0 ? "倍速" : "\(engine.rate)x"
    }

    private func hud(_ text: String) -> some View {
        HStack(spacing: 8) {
            if let icon = hudIcon { Image(systemName: icon).font(.footnote) }
            Text(text).font(.footnote.monospacedDigit())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.6), in: Capsule())
    }

    // MARK: 逻辑

    private func attachCurrent() {
        guard let target = store.playTarget else { return }
        updateNowPlaying()
        scheduleHide()

        // 只走流式：取头部 512KB 就能起播，播到哪取到哪。
        // 不再有「整集下载」这条退路 —— 那条路要下 6MB 再解密，正是卡顿的来源。
        let vid = target.episodeId
        let startAt = store.resumeSeconds
        DebugTrace.mark("attachCurrent: 建会话 vid=\(vid)")
        Task {
            guard let session = await store.makeStreamSession(vid: vid) else {
                await MainActor.run { engine.failed = "取流失败，请重试" }
                DebugTrace.mark("attachCurrent: 建会话失败")
                return
            }
            DebugTrace.mark("attachCurrent: 会话就绪")
            await MainActor.run {
                engine.load(session: session, startAt: startAt)
            }
        }
    }

    private func bindCommands() {
        // 幂等：addTarget 每次调用都会新增一个监听器，
        // onAppear 只要多触发一次，按一下「下一集」就会连跳好几集
        guard !commandsBound else { return }
        commandsBound = true

        engine.onTick = { pos, dur in
            guard let t = store.playTarget, dur > 0 else { return }
            store.recordProgress(
                dramaId: t.dramaId, dramaTitle: t.dramaTitle, cover: "",
                episodeIndex: t.episodeIndex, episodeId: t.episodeId,
                position: pos, duration: dur
            )
        }
        engine.onEnd = {
            if store.autoNext { store.playNext() }
        }

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { _ in
            Task { @MainActor in engine.play() }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in engine.pause() }
            return .success
        }
        center.nextTrackCommand.addTarget { _ in
            Task { @MainActor in store.playNext() }
            return .success
        }
        center.previousTrackCommand.addTarget { _ in
            Task { @MainActor in store.playPrevious() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in engine.seek(to: e.positionTime) }
            return .success
        }
    }

    private func clearRemoteCommands() {
        commandsBound = false
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func updateNowPlaying() {
        guard let target = target else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: "第 \(target.episodeIndex + 1) 集",
            MPMediaItemPropertyAlbumTitle: target.dramaTitle,
            MPMediaItemPropertyPlaybackDuration: engine.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: engine.position,
            MPNowPlayingInfoPropertyPlaybackRate: engine.isPlaying ? 1.0 : 0.0,
        ]
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func saveProgress() {
        guard let t = target, engine.duration > 0 else { return }
        store.recordProgress(
            dramaId: t.dramaId, dramaTitle: t.dramaTitle, cover: "",
            episodeIndex: t.episodeIndex, episodeId: t.episodeId,
            position: engine.position, duration: engine.duration
        )
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showControls = false
                }
            }
        }
    }

    private func setSystemVolume(_ value: Float) {
        // 系统音量没有公开 setter，只能借 MPVolumeView 内部的 slider
        let box = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        guard let slider = box.subviews.compactMap({ $0 as? UISlider }).first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            slider.value = value
        }
    }
}

// MARK: - 选集面板

struct EpisodePicker: View {
    @ObservedObject var store: AppStore
    let onPick: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.adaptive(minimum: 58), spacing: 10)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(Array(store.episodes.enumerated()), id: \.element.id) { index, ep in
                        cell(index: index, ep: ep)
                    }
                }
                .padding(16)
            }
            .navigationTitle("选集（共 \(store.episodes.count) 集）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func cell(index: Int, ep: Episode) -> some View {
        let selected = store.playTarget?.episodeIndex == ep.index
        return Button {
            onPick(index)
        } label: {
            Text("\(ep.index + 1)")
                .font(.subheadline.monospacedDigit())
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    selected ? Color.red : Color.secondary.opacity(0.15),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}
