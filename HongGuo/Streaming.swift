import Foundation
import AVFoundation

/// 流式片源：用自定义 scheme 喂给 AVPlayer，
/// 播放器要哪一段就现取现解，不必等整集下载完。
///
/// 明文布局：plainHead(0..plainMdatPayload) 之后是 mdat 负载。
/// 明文偏移 p 映射回原始文件：p < plainMdatPayload 时 o = p，否则 o = p + delta。
final class StreamSession {
    let vid: String
    let sourceURL: URL
    let info: StreamInit
    let asset: AVURLAsset
    let loader: StreamLoader

    init(vid: String, sourceURL: URL, info: StreamInit) {
        self.vid = vid
        self.sourceURL = sourceURL
        self.info = info
        self.loader = StreamLoader(info: info, sourceURL: sourceURL)
        let fake = URL(string: "\(StreamLoader.scheme)://\(vid).mp4")!
        self.asset = AVURLAsset(url: fake, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
        ])
        self.asset.resourceLoader.setDelegate(self.loader, queue: self.loader.queue)
    }

    func tearDown() {
        loader.cancelAll()
        Chain.shared.streamClose(sid: vid)
    }
}

/// 拦截 AVPlayer 的 Range 请求，按需取密文、解密、回填。
final class StreamLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "hgstream"

    let queue = DispatchQueue(label: "hongguo.stream-loader")

    private let info: StreamInit
    private let sourceURL: URL
    private let session: URLSession
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var working = false
    private var cancelled = false
    /// 头部区域已经全在内存里，直接切片，不用再下载
    private let headData: Data

    init(info: StreamInit, sourceURL: URL) {
        self.info = info
        self.sourceURL = sourceURL
        self.headData = info.plainHead
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        cfg.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: cfg)
        super.init()
    }

    func cancelAll() {
        queue.async {
            self.cancelled = true
            for r in self.pending { r.finishLoading(with: NSError(domain: "hgstream", code: -1)) }
            self.pending.removeAll()
            self.session.invalidateAndCancel()
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        queue.async { [weak self] in
            guard let self = self, !self.cancelled else { return }
            self.pending.append(loadingRequest)
            self.drain()
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        queue.async { [weak self] in
            self?.pending.removeAll { $0 === loadingRequest }
        }
    }

    // MARK: - 串行处理

    private func drain() {
        guard !working, !cancelled, let request = pending.first else { return }
        working = true

        // 播放器先问容器元信息
        if let infoReq = request.contentInformationRequest {
            infoReq.contentType = "video/mp4"
            infoReq.contentLength = Int64(info.plainLen)
            infoReq.isByteRangeAccessSupported = true
            finish(request)
            return
        }

        guard let dataReq = request.dataRequest else {
            finish(request)
            return
        }

        let plainStart = Int(dataReq.requestedOffset)
        var plainEnd = plainStart + dataReq.requestedLength
        if plainEnd > info.plainLen { plainEnd = info.plainLen }
        if plainStart >= plainEnd {
            finish(request)
            return
        }

        serve(plainStart: plainStart, plainEnd: plainEnd, request: request)
    }

    private func finish(_ request: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === request }
        request.finishLoading()
        working = false
        queue.async { self.drain() }
    }

    private func fail(_ request: AVAssetResourceLoadingRequest, _ message: String) {
        pending.removeAll { $0 === request }
        request.finishLoading(with: NSError(
            domain: "hgstream",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: message]
        ))
        working = false
        queue.async { self.drain() }
    }

    /// 把明文范围切成「头部段」和「mdat 段」，分别取。
    private func serve(plainStart: Int, plainEnd: Int, request: AVAssetResourceLoadingRequest) {
        guard let dataReq = request.dataRequest else {
            finish(request)
            return
        }

        // 整段都在头部里
        if plainEnd <= info.plainHeadLen {
            dataReq.respond(with: headData.subdata(in: plainStart..<plainEnd))
            finish(request)
            return
        }

        // 跨头部与 mdat：先给头部那截
        if plainStart < info.plainHeadLen {
            let headPart = headData.subdata(in: plainStart..<info.plainHeadLen)
            dataReq.respond(with: headPart)
            let restStart = info.plainHeadLen
            fetchMdat(plainStart: restStart, plainEnd: plainEnd, request: request, dataReq: dataReq)
            return
        }

        fetchMdat(plainStart: plainStart, plainEnd: plainEnd, request: request, dataReq: dataReq)
    }

    private func fetchMdat(
        plainStart: Int,
        plainEnd: Int,
        request: AVAssetResourceLoadingRequest,
        dataReq: AVAssetResourceLoadingDataRequest
    ) {
        let origStart = plainStart + info.delta
        let origEnd = plainEnd + info.delta

        // 解密必须按 sample 边界对齐，否则分片解不完整
        let aligned = Chain.shared.streamAlign(start: origStart, end: origEnd, sid: self.info.vid) ?? (origStart, origEnd)
        var fetchEnd = aligned.1
        if fetchEnd > info.plainLen + info.delta { fetchEnd = info.plainLen + info.delta }
        guard fetchEnd > aligned.0 else {
            fail(request, "范围异常")
            return
        }

        let wantStart = origStart
        let wantEnd = origEnd
        let rangeHeader = "bytes=\(aligned.0)-\(fetchEnd - 1)"

        var req = URLRequest(url: sourceURL)
        req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        req.timeoutInterval = 20

        session.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            self.queue.async {
                if self.cancelled { return }
                guard let data = data, error == nil else {
                    self.fail(request, "取流失败: \(error?.localizedDescription ?? "空响应")")
                    return
                }
                guard let plain = Chain.shared.streamDecrypt(chunk: data, origOffset: aligned.0, sid: self.info.vid) else {
                    self.fail(request, "解密失败")
                    return
                }
                // plain 对应原始 [aligned.0, aligned.0 + plain.count)
                let from = wantStart - aligned.0
                let to = min(wantEnd - aligned.0, plain.count)
                guard from >= 0, to > from else {
                    self.fail(request, "解密范围不足")
                    return
                }
                dataReq.respond(with: plain.subdata(in: from..<to))
                self.finish(request)
            }
        }.resume()
    }
}