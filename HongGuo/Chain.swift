import Foundation
import JavaScriptCore
import Security

/// 设备身份：上游校验 query 里的 device_id（10~20 位十进制），iid 不能乱填。
struct DeviceIdentity {
    var deviceId: String
    var iid: String

    static let storageKey = "hg.device.id"

    static func load() -> DeviceIdentity {
        let d = UserDefaults.standard
        if let saved = d.string(forKey: storageKey), (10...20).contains(saved.count),
           saved.allSatisfy({ $0.isNumber }) {
            return DeviceIdentity(deviceId: saved, iid: "0")
        }
        var digits = ""
        for _ in 0..<16 {
            digits.append(String(Int.random(in: 0...9)))
        }
        if digits.hasPrefix("0") { digits = "1" + digits.dropFirst() }
        d.set(digits, forKey: storageKey)
        return DeviceIdentity(deviceId: digits, iid: "0")
    }
}

/// 一集的播放信息
struct PlaybackInfo {
    var url: String
    var spadeA: String
    var codec: String
    var definition: String
    var size: Int
    var encrypt: Bool
}

/// JavaScriptCore 宿主：加载 runtime.js，对外只暴露「签名」「解密」「取流」三件事。
/// JS 侧要把请求发出去时回调 __httpSend，Swift 用 URLSession 真正发，回来后调 __httpDone。
final class Chain {
    static let shared = Chain()

    private let ctx: JSContext
    private let runtime: JSValue?
    private let lock = NSRecursiveLock()
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()
    private(set) var bootError: String?

    private init() {
        let context: JSContext = JSContext()
        ctx = context
        ctx.exceptionHandler = { _, exception in
            guard let exception = exception else { return }
            NSLog("[hongguo-js] %@", String(describing: exception))
        }

        // 系统真随机：runtime 内部 crypto.randomBytes 会优先用它
        let randomHex: @convention(block) (Int) -> String = { count in
            var bytes = [UInt8](repeating: 0, count: max(1, count))
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        ctx.setObject(randomHex, forKeyedSubscript: "__randomHex" as NSString)

        // 资源可能被 Xcode 拍平到 bundle 根，也可能保留 jsc/ 子目录，两处都找
        let url = Bundle.main.url(forResource: "runtime", withExtension: "js")
            ?? Bundle.main.url(forResource: "runtime", withExtension: "js", subdirectory: "jsc")
        guard let scriptURL = url, let code = try? String(contentsOf: scriptURL, encoding: .utf8) else {
            runtime = nil
            bootError = "runtime.js 没有打进 App"
            return
        }

        ctx.evaluateScript(code)
        let value = ctx.objectForKeyedSubscript("HongGuoRuntime")
        if value == nil || value!.isUndefined {
            runtime = nil
            bootError = "runtime.js 加载后未导出 HongGuoRuntime"
        } else {
            runtime = value
            bootError = nil
        }
    }

    var isReady: Bool { runtime != nil }

    // MARK: - 网络桥
    // JS 里 util/http 的实现会把请求交给 __httpSend，
    // 必须等它就位后再调用取流，否则 JS 会报「宿主没有提供 __httpSend」。
    private var httpBridgeInstalled = false

    private func installHTTPBridge() {
        if httpBridgeInstalled { return }
        httpBridgeInstalled = true

        let send: @convention(block) (Int, String, String, String, String, Int) -> Void = {
            [weak self] requestId, urlString, method, headersJson, bodyBase64, timeoutMs in
            guard let self = self else { return }
            guard let url = URL(string: urlString) else {
                self.finishRequest(requestId, ok: false, status: 0, headers: "{}", body: "", error: "URL 非法")
                return
            }

            var request = URLRequest(url: url)
            request.httpMethod = method.isEmpty ? "GET" : method
            let seconds = Double(min(max(timeoutMs, 1000), 60000)) / 1000.0
            request.timeoutInterval = seconds

            if let data = headersJson.data(using: .utf8),
               let headers = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                for (key, value) in headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
            }
            if !bodyBase64.isEmpty, let body = Data(base64Encoded: bodyBase64) {
                request.httpBody = body
            }

            self.session.dataTask(with: request) { data, response, error in
                let http = response as? HTTPURLResponse
                var headerJson = "{}"
                if let all = http?.allHeaderFields {
                    var flat: [String: String] = [:]
                    for (key, value) in all {
                        if let k = key as? String { flat[k] = String(describing: value) }
                    }
                    if let encoded = try? JSONSerialization.data(withJSONObject: flat),
                       let text = String(data: encoded, encoding: .utf8) {
                        headerJson = text
                    }
                }
                self.finishRequest(
                    requestId,
                    ok: error == nil,
                    status: http?.statusCode ?? 0,
                    headers: headerJson,
                    body: (data ?? Data()).base64EncodedString(),
                    error: error?.localizedDescription ?? ""
                )
            }.resume()
        }
        ctx.setObject(send, forKeyedSubscript: "__httpSend" as NSString)
    }

    private func finishRequest(_ id: Int, ok: Bool, status: Int, headers: String, body: String, error: String) {
        lock.lock()
        defer { lock.unlock() }
        let done = ctx.objectForKeyedSubscript("__httpDone")
        done?.call(withArguments: [id, ok, status, headers, body, error])
    }

    // MARK: - 签名

    /// 六个签名头。失败返回空字典，由调用方给出可读错误。
    func sign(url: String, body: Data?, epoch: Int, device: DeviceIdentity) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        guard let runtime = runtime else { return [:] }
        guard let fn = runtime.objectForKeyedSubscript("sign"), !fn.isUndefined else { return [:] }

        let bodyValue: JSValue
        if let body = body {
            bodyValue = JSValue(object: Array(body), in: ctx) ?? JSValue(nullIn: ctx)!
        } else {
            bodyValue = JSValue(nullIn: ctx)!
        }
        let deviceValue = JSValue(object: ["device_id": device.deviceId, "iid": device.iid], in: ctx)!

        guard let result = fn.call(withArguments: [url, bodyValue, epoch, deviceValue]),
              let dict = result.toDictionary() as? [String: String] else {
            return [:]
        }
        return dict
    }

    /// 签名分支判据：返回 1 表示上游拒绝这个签名变体，需要换 _rticket 重签
    func branchOf(url: String, body: Data?, epoch: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let runtime = runtime,
              let fn = runtime.objectForKeyedSubscript("branchOf") else { return 0 }
        let bodyValue: JSValue = body.map { JSValue(object: Array($0), in: ctx) ?? JSValue(nullIn: ctx)! } ?? JSValue(nullIn: ctx)!
        guard let result = fn.call(withArguments: [url, bodyValue, epoch]) else { return 0 }
        return result.toInt32() == 1 ? 1 : 0
    }

    // MARK: - 解密

    /// spade_a → content key，方便界面显示与排错
    func spadeToKey(_ spadeBase64: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let runtime = runtime,
              let fn = runtime.objectForKeyedSubscript("spadeToKey"),
              let result = fn.call(withArguments: [spadeBase64])?.toDictionary() as? [String: Any],
              let key = result["key"] as? String, key.count == 32 else { return nil }
        return key
    }

    /// 解密整集：输入密文，返回可直接喂给 AVPlayer 的明文 mp4 字节。
    func decrypt(spadeBase64: String, cipher: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let runtime = runtime,
              let fn = runtime.objectForKeyedSubscript("decryptToBase64") else { return nil }

        let base64 = cipher.base64EncodedString()
        guard let result = fn.call(withArguments: [spadeBase64, base64]),
              let dict = result.toDictionary() as? [String: Any],
              let out = dict["base64"] as? String else { return nil }
        return Data(base64Encoded: out)
    }

    // MARK: - 取流
    // 走 runtime 里 app-source 的完整链路：注册播放身份 → v5 签名 → 选流。
    func playback(vid: String, quality: String = "best") async throws -> PlaybackInfo {
        installHTTPBridge()

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let resumeOnce: (Result<PlaybackInfo, Error>) -> Void = { result in
                self.lock.lock()
                let already = resumed
                resumed = true
                self.lock.unlock()
                guard !already else { return }
                continuation.resume(with: result)
            }

            lock.lock()
            guard let runtime = runtime,
                  let fn = runtime.objectForKeyedSubscript("playbackAsync") else {
                lock.unlock()
                resumeOnce(.failure(HGError("运行时未就绪，无法取流")))
                return
            }

            let done: @convention(block) (Bool, String) -> Void = { ok, payload in
                if !ok {
                    resumeOnce(.failure(HGError(payload.isEmpty ? "取流失败" : payload)))
                    return
                }
                guard let data = payload.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let url = json["url"] as? String, !url.isEmpty else {
                    resumeOnce(.failure(HGError("取流返回的数据无法解析")))
                    return
                }
                let info = PlaybackInfo(
                    url: url,
                    spadeA: (json["spadeA"] as? String) ?? "",
                    codec: (json["codec"] as? String) ?? "",
                    definition: (json["definition"] as? String) ?? "",
                    size: (json["size"] as? Int) ?? 0,
                    encrypt: (json["encrypt"] as? Bool) ?? false
                )
                resumeOnce(.success(info))
            }
            // 回调键必须唯一。预取和切集可能同时取流，用固定键会让后一次
            // 覆盖前一次，于是先发起的那次永远收不到回调 —— 表现就是「下一集很慢」。
            let callbackKey = "__hgPlaybackDone_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            ctx.setObject(done, forKeyedSubscript: callbackKey as NSString)
            guard let callback = ctx.objectForKeyedSubscript(callbackKey) else {
                lock.unlock()
                resumeOnce(.failure(HGError("回调注入失败")))
                return
            }
            fn.call(withArguments: [vid, quality, callback])
            lock.unlock()
        }
    }

    // MARK: - 解密（后台线程）

    /// 解密专用的 JSContext。
    ///
    /// 主上下文的解密跑在调用线程上，4MB 要 370ms 左右；播放中做这件事
    /// 正好卡住主线程，画面就会一顿。这里单开一个上下文，固定在自己的
    /// 串行队列上跑，和主上下文互不干扰。
    final class DecryptWorker {
        private let queue = DispatchQueue(label: "hongguo.decrypt", qos: .userInitiated)
        private var context: JSContext?
        private var ready = false
        private var warmedUp = false

        /// 只允许在 queue 上调用。首次调用会同步加载并编译 runtime.js。
        private func loadIfNeeded() {
            guard !warmedUp else { return }
            warmedUp = true
            guard let url = Bundle.main.url(forResource: "runtime", withExtension: "js")
                ?? Bundle.main.url(forResource: "runtime", withExtension: "js", subdirectory: "jsc"),
                  let code = try? String(contentsOf: url, encoding: .utf8) else { return }
            guard let ctx = JSContext() else { return }
            ctx.exceptionHandler = { _, exception in
                guard let exception = exception else { return }
                NSLog("[hongguo-js-decrypt] %@", String(describing: exception))
            }
            ctx.evaluateScript(code)
            guard let rt = ctx.objectForKeyedSubscript("HongGuoRuntime"), !rt.isUndefined else { return }
            context = ctx
            ready = true
        }

        func warmUp() {
            queue.async { [weak self] in
                self?.loadIfNeeded()
            }
        }

        func decrypt(spade: String, cipher: Data, completion: @escaping (Data?) -> Void) {
            queue.async { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                // 同队列内同步执行，第一次解密也能直接用上上下文
                self.loadIfNeeded()
                guard self.ready,
                      let ctx = self.context,
                      let rt = ctx.objectForKeyedSubscript("HongGuoRuntime"),
                      let fn = rt.objectForKeyedSubscript("decryptToBase64") else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                let base64 = cipher.base64EncodedString()
                var output: Data?
                if let result = fn.call(withArguments: [spade, base64]),
                   let dict = result.toDictionary() as? [String: Any],
                   let text = dict["base64"] as? String {
                    output = Data(base64Encoded: text)
                }
                DispatchQueue.main.async { completion(output) }
            }
        }

        // MARK: - 流式（在 ResourceLoader 的后台队列里同步调用）

        /// JS 侧 stream* 返回的是 JSON.stringify 的结果，不是 JSObject，
        /// 必须当字符串解析。toDictionary() 在这里永远拿不到东西。
        private func jsonDict(_ value: JSValue?) -> [String: Any]? {
            guard let value = value, !value.isUndefined, !value.isNull,
                  let text = value.toString(),
                  let data = text.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        /// 十六进制字符串转字节。奇数长度或非法字符返回空。
        private func hexBytes(_ s: String) -> [UInt8] {
            let chars = Array(s.utf8)
            guard chars.count % 2 == 0 else { return [] }
            var out = [UInt8]()
            out.reserveCapacity(chars.count / 2)
            var i = 0
            while i + 1 < chars.count {
                func nibble(_ c: UInt8) -> UInt8? {
                    switch c {
                    case 0x30...0x39: return c - 0x30
                    case 0x41...0x46: return c - 0x41 + 10
                    case 0x61...0x66: return c - 0x61 + 10
                    default: return nil
                    }
                }
                guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return [] }
                out.append((hi << 4) | lo)
                i += 2
            }
            return out
        }

        /// 把 JS 送来的 track 字典拆成采样表
        private func trackInit(_ dict: Any?) -> StreamTrackInit? {
            guard let d = dict as? [String: Any] else { return nil }
            let ivWidth = (d["ivWidth"] as? NSNumber)?.intValue ?? 16
            let offs = (d["off"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            let sizes = (d["sz"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            guard !offs.isEmpty, offs.count == sizes.count else { return nil }
            return StreamTrackInit(
                handler: d["handler"] as? String ?? "",
                ivWidth: ivWidth / 2,
                baseIv: d["baseIv"] as? String ?? "",
                offsets: offs,
                sizes: sizes,
                ivs: hexBytes(d["ivs"] as? String ?? "")
            )
        }

        func streamOpenSync(head: Data, fileLen: Int, spadeA: String, sid: String) -> StreamInit? {
            var out: StreamInit?
            queue.sync {
                loadIfNeeded()
                guard ready,
                      let ctx = context,
                      let rt = ctx.objectForKeyedSubscript("HongGuoRuntime"),
                      let fn = rt.objectForKeyedSubscript("streamOpen") else { return }
                guard let res = fn.call(withArguments: [head.base64EncodedString(), fileLen, spadeA, sid]),
                      let dict = jsonDict(res),
                      dict["error"] == nil else { return }
                guard let headB64 = dict["plainHead"] as? String,
                      let plainHead = Data(base64Encoded: headB64),
                      let count = dict["sampleCount"] as? NSNumber,
                      count.intValue > 0 else { return }
                var parsed = StreamInit(
                    vid: sid,
                    plainHead: plainHead,
                    plainHeadLen: (dict["plainHeadLen"] as? NSNumber)?.intValue ?? plainHead.count,
                    plainLen: (dict["plainLen"] as? NSNumber)?.intValue ?? 0,
                    plainMdatPayload: (dict["plainMdatPayload"] as? NSNumber)?.intValue ?? 0,
                    origMdatPayload: (dict["mdatPayloadOrig"] as? NSNumber)?.intValue ?? 0,
                    delta: (dict["delta"] as? NSNumber)?.intValue ?? 0,
                    sampleCount: count.intValue
                )
                parsed.keyBytes = hexBytes(dict["keyHex"] as? String ?? "")
                parsed.video = trackInit(dict["video"])
                parsed.audio = trackInit(dict["audio"])
                out = parsed
            }
            return out
        }

        func streamAlignSync(start: Int, end: Int, sid: String) -> (Int, Int)? {
            var out: (Int, Int)?
            queue.sync {
                loadIfNeeded()
                guard ready,
                      let ctx = context,
                      let rt = ctx.objectForKeyedSubscript("HongGuoRuntime"),
                      let fn = rt.objectForKeyedSubscript("streamAlign") else { return }
                guard let res = fn.call(withArguments: [start, end, sid]),
                      let dict = jsonDict(res),
                      dict["error"] == nil,
                      let a = dict["start"] as? NSNumber,
                      let b = dict["end"] as? NSNumber else { return }
                out = (a.intValue, b.intValue)
            }
            return out
        }

        func streamDecryptSync(chunk: Data, origOffset: Int, sid: String) -> Data? {
            var out: Data?
            queue.sync {
                loadIfNeeded()
                guard ready,
                      let ctx = context,
                      let rt = ctx.objectForKeyedSubscript("HongGuoRuntime"),
                      let fn = rt.objectForKeyedSubscript("streamDecrypt") else { return }
                guard let res = fn.call(withArguments: [chunk.base64EncodedString(), origOffset, sid]),
                      let dict = jsonDict(res),
                      dict["error"] == nil,
                      let text = dict["base64"] as? String else { return }
                out = Data(base64Encoded: text)
            }
            return out
        }

        func streamCloseSync(sid: String) {
            queue.sync {
                guard ready,
                      let ctx = context,
                      let rt = ctx.objectForKeyedSubscript("HongGuoRuntime"),
                      let fn = rt.objectForKeyedSubscript("streamClose") else { return }
                fn.call(withArguments: [sid])
            }
        }
    }

    private let decryptWorker = DecryptWorker()

    /// 提前把解密上下文热起来，避免第一次解密多等一截
    func warmUpDecryptor() {
        decryptWorker.warmUp()
    }

    /// 后台解密，不占用主线程
    func decryptAsync(spadeBase64: String, cipher: Data) async -> Data? {
        await withCheckedContinuation { continuation in
            decryptWorker.decrypt(spade: spadeBase64, cipher: cipher) { result in
                continuation.resume(returning: result)
            }
        }
    }

    // MARK: - 流式播放

    /// 用文件头部建立流式会话：之后可以按任意范围解密，不必等整集下载完。
    /// 后台线程版：首次 evaluateScript 有几百毫秒，绝不能压在主线程上
    func streamOpenAsync(head: Data, fileLen: Int, spadeBase64: String, sid: String) async -> StreamInit? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: self.streamOpen(
                    head: head, fileLen: fileLen, spadeBase64: spadeBase64, sid: sid
                ))
            }
        }
    }

    func streamOpen(head: Data, fileLen: Int, spadeBase64: String, sid: String) -> StreamInit? {
        decryptWorker.streamOpenSync(head: head, fileLen: fileLen, spadeA: spadeBase64, sid: sid)
    }

    /// 把明文范围扩展到 sample 边界，返回对应的原始文件范围。
    func streamAlign(start: Int, end: Int, sid: String) -> (Int, Int)? {
        decryptWorker.streamAlignSync(start: start, end: end, sid: sid)
    }

    /// 解密一段原始文件的密文。
    func streamDecrypt(chunk: Data, origOffset: Int, sid: String) -> Data? {
        decryptWorker.streamDecryptSync(chunk: chunk, origOffset: origOffset, sid: sid)
    }

    func streamClose(sid: String) {
        decryptWorker.streamCloseSync(sid: sid)
    }

    /// 启动自检：算法跑一遍，界面能据此判断运行时是否健康
    func selfTest() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard let runtime = runtime,
              let fn = runtime.objectForKeyedSubscript("selfTest") else { return [:] }
        return (fn.call(withArguments: [])?.toDictionary() as? [String: Any]) ?? [:]
    }
}

/// 一条轨的采样表与逐帧 IV，全部交给 Swift 自己解密用。
struct StreamTrackInit {
    let handler: String
    let ivWidth: Int          // 每帧 IV 的字节数（8 或 16）
    let baseIv: String
    let offsets: [Int]        // 原始文件坐标
    let sizes: [Int]
    /// 扁平存放：第 i 帧的 IV 是 ivs[i*ivWidth ..< (i+1)*ivWidth]
    let ivs: [UInt8]

    var count: Int { offsets.count }

    func iv(at index: Int) -> [UInt8]? {
        guard ivWidth > 0, index >= 0, (index + 1) * ivWidth <= ivs.count else { return nil }
        return Array(ivs[(index * ivWidth)..<((index + 1) * ivWidth)])
    }
}

/// 一次流式会话的元信息（由 JS 侧建立索引后返回）
struct StreamInit {
    let vid: String
    let plainHead: Data        // 剥离加密信令后的文件头部
    let plainHeadLen: Int
    let plainLen: Int          // 明文总长
    let plainMdatPayload: Int  // 明文里 mdat 负载起点
    let origMdatPayload: Int   // 原始文件里 mdat 负载起点
    let delta: Int             // 原始 → 明文 的偏移差
    let sampleCount: Int

    /// 解密材料：有了这些，Swift 可以完全绕开 JS 桥自己解
    var keyBytes: [UInt8] = []
    var video: StreamTrackInit?
    var audio: StreamTrackInit?
}
