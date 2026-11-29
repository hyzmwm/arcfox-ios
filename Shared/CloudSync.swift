import Foundation
import CryptoKit

/// 云同步中转：证书没有 App Group 权限（如全能签普通证书）时的兜底通道。
/// 主 App 把全量键值（车况缓存 + 登录态 + 设置）压缩加密后发布到 EMQX 公共 broker
/// 的私有主题（retained 消息），小组件扩展用「同步码」（即主题名）拉回并导入本地存储，
/// 之后控车/刷新照常工作。EMQX（杭州公司，broker.emqx.io）国内可直连，无需注册账号。
/// 载荷：JSON → zlib 压缩 → AES-GCM 加密（密钥由同步码派生）→ base64。
/// 主题：arcfox3/<同步码>。
enum CloudSync {
    private static let marker = "arcfox-widget-sync"

    static func relayTopic(_ code: String) -> String { "arcfox3/" + code }

    static var enabled: Bool {
        get { Store.getInt(Store.kCloudOn, 0) == 1 }
        set { Store.setInt(Store.kCloudOn, newValue ? 1 : 0) }
    }

    static var topic: String { Store.get(Store.kCloudTopic) }

    /// 生成新的同步码（随机私有主题名，不可猜测）。
    @discardableResult
    static func newTopic() -> String {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        var s = ""
        for _ in 0..<14 { s.append(chars.randomElement()!) }
        Store.set(Store.kCloudTopic, s)
        return s
    }

    static var lastUploadText: String {
        let ts = Store.getLong(Store.kCloudTs, 0)
        guard ts > 0 else { return "还没上传过" }
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        return "上次上传 " + df.string(from: Date(timeIntervalSince1970: Double(ts) / 1000))
    }

    private static func aesKey(_ code: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data((marker + "|" + code).utf8)))
    }

    private static func seal(_ dict: [String: Any], code: String) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let json = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        do {
            let z = try (json as NSData).compressed(using: .zlib) as Data
            guard let box = try? AES.GCM.seal(z, using: aesKey(code)),
                  let combined = box.combined else { return nil }
            return combined.base64EncodedString()
        } catch { return nil }
    }

    private static func open(_ b64: String, code: String) -> [String: Any]? {
        guard let raw = Data(base64Encoded: b64) else { return nil }
        do {
            let box = try AES.GCM.SealedBox(combined: raw)
            let z = try AES.GCM.open(box, using: aesKey(code))
            let json = try (z as NSData).decompressed(using: .zlib) as Data
            return (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
        } catch { return nil }
    }

    /// 主 App 上传（后台线程调用）。返回 nil = 成功，否则错误信息。
    @discardableResult
    static func upload() -> String? {
        guard enabled else { return nil }
        let code = topic
        guard !code.isEmpty else { return "没有同步码" }
        guard let payload = seal(Store.exportDict(), code: code) else { return "载荷编码失败" }
        guard payload.count < 200_000 else { return "载荷过大(\(payload.count)B)" }
        let mqtt = MiniMQTT(topic: relayTopic(code))
        let err = mqtt.publish(payload: Data(payload.utf8))
        if err == nil {
            Store.setLong(Store.kCloudTs, Int64(Date().timeIntervalSince1970 * 1000))
            return nil
        }
        return "上传失败：" + (err ?? "未知")
    }

    /// 小组件下载并导入本地。返回 nil = 成功，否则错误信息。
    @discardableResult
    static func download(code: String) -> String? {
        guard !code.isEmpty else { return "未配置同步码" }
        let mqtt = MiniMQTT(topic: relayTopic(code))
        let (data, err) = mqtt.subscribeOnce()
        guard let data = data else { return err ?? "未取到" }
        guard let msg = String(data: data, encoding: .utf8) else { return "载荷无效" }
        guard let dict = open(msg, code: code) else { return "解密失败（同步码不一致？）" }
        Store.importDict(dict)
        return nil
    }
}
