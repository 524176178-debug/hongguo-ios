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
            ctx.setObject(done, forKeyedSubscript: "__hgPlaybackDone" as NSString)
            guard let callback = ctx.objectForKeyedSubscript("__hgPlaybackDone") else {
                lock.unlock()
                resumeOnce(.failure(HGError("回调注入失败")))
                return
            }
            fn.call(withArguments: [vid, quality, callback])
            lock.unlock()
        }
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
