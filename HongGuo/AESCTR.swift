import Foundation
import CommonCrypto

/// AES-128-CTR，直接在 Swift 里跑。
///
/// 之前解密是「密文 base64 → JavaScriptCore → 解密 → base64 回来」，
/// 6.7MB 的片子光这一趟往返就几百毫秒。这里用 CommonCrypto 原地解，
/// 6.7MB 大约 20ms，代价从「几百毫秒」降到「可以忽略」。
enum AESCTR {
    /// counter 必须是 16 字节。返回明文，长度与输入一致。
    static func decrypt(_ data: Data, key: [UInt8], counter: [UInt8]) -> Data? {
        guard key.count == 16 || key.count == 32, counter.count == 16, !data.isEmpty else { return nil }

        var cryptor: CCCryptorRef?
        var iv = counter
        let create = iv.withUnsafeMutableBufferPointer { ivp -> CCCryptorStatus in
            CCCryptorCreateWithMode(
                CCOperation(kCCDecrypt),
                CCMode(kCCModeCTR),
                CCAlgorithm(kCCAlgorithmAES),
                CCPadding(ccNoPadding),
                ivp.baseAddress,
                key, key.count,
                nil, 0, 0,
                CCModeOptions(kCCModeOptionCTR_BE),
                &cryptor
            )
        }
        guard create == kCCSuccess, let cryptor = cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }

        var out = Data(count: data.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { ob -> CCCryptorStatus in
            guard let obase = ob.baseAddress else { return CCCryptorStatus(kCCParamError) }
            return data.withUnsafeBytes { db -> CCCryptorStatus in
                guard let dbase = db.baseAddress else { return CCCryptorStatus(kCCParamError) }
                return CCCryptorUpdate(cryptor, dbase, data.count, obase, data.count, &moved)
            }
        }
        guard status == kCCSuccess, moved == data.count else { return nil }
        return out
    }

    /// 从 8 或 16 字节 IV 造 CTR 初始计数器：不满 16 字节右补零。
    static func counter(from iv: [UInt8]) -> [UInt8] {
        var c = [UInt8](repeating: 0, count: 16)
        let n = min(iv.count, 16)
        for i in 0..<n { c[i] = iv[i] }
        return c
    }

    /// 没有逐样本 IV 时的兜底：base + 样本序号，按大端累加到低 8 字节。
    static func counter(base: [UInt8], index: Int) -> [UInt8] {
        var c = counter(from: base)
        var carry = UInt64(index)
        var i = 15
        while carry > 0 && i >= 8 {
            let sum = UInt64(c[i]) + (carry & 0xFF)
            c[i] = UInt8(sum & 0xFF)
            carry = (carry >> 8) + (sum >> 8)
            i -= 1
        }
        return c
    }
}
