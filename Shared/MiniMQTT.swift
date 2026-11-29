import Foundation

/// 极简 MQTT 3.1.1 客户端（QoS0 + retained），跑在 WebSocket 之上。
/// 用于国内可直连的 EMQX 公共 broker（wss://broker.emqx.io:8084/mqtt），
/// retained 消息语义 = 「取最新一条」，替代被墙的 ntfy.sh。
/// 单连接 / 单主题 / 用完即断，不做自动重连（调用方控制重试与超时）。
final class MiniMQTT: NSObject, URLSessionWebSocketDelegate {

    enum Mode {
        case publish(Data)   // 发一条 retained 消息
        case subscribe       // 订阅并等第一条（含 retained）消息
    }

    private let url = URL(string: "wss://broker.emqx.io:8084/mqtt")!
    private let topic: String
    private let clientID: String

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var sem: DispatchSemaphore?
    private var mode: Mode = .subscribe
    private let lock = NSLock()
    private var finished = false
    private var errorMsg: String?
    private var timedOut = false
    var firstPayload: Data?

    init(topic: String) {
        self.topic = topic
        let chars = "abcdefghijklmnopqrstuvwxyz0123456789"
        var id = "arcfox3-"
        for _ in 0..<10 { id.append(chars.randomElement()!) }
        self.clientID = id
        super.init()
    }

    // MARK: - 对外

    /// 发布 retained 消息。返回 nil = 成功，否则错误信息。
    @discardableResult
    func publish(payload: Data, timeout: TimeInterval = 12) -> String? {
        run(mode: .publish(payload), timeout: timeout)
        return errorMsg
    }

    /// 订阅并等待第一条（含 retained）消息。返回 (载荷, 错误)，二选一。
    func subscribeOnce(timeout: TimeInterval = 18) -> (Data?, String?) {
        run(mode: .subscribe, timeout: timeout)
        if let p = firstPayload { return (p, nil) }
        if timedOut { return (nil, "云端还没有数据，请先在App里点「立即上传」") }
        return (nil, errorMsg ?? "连接失败")
    }

    // MARK: - 运行

    private func run(mode m: Mode, timeout: TimeInterval) {
        lock.lock(); finished = false; errorMsg = nil; timedOut = false; firstPayload = nil; lock.unlock()
        mode = m
        sem = DispatchSemaphore(value: 0)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 5
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: OperationQueue())
        session = s
        let t = s.webSocketTask(with: url, protocols: ["mqtt"])
        task = t
        t.resume()
        let waitResult = sem?.wait(timeout: .now() + timeout + 2)
        if waitResult == .timedOut {
            lock.lock()
            timedOut = true
            if errorMsg == nil && firstPayload == nil { errorMsg = "连接超时" }
            lock.unlock()
        }
        t.cancel(with: .goingAway, reason: nil)
        s.invalidateAndCancel()
    }

    private func finish(_ err: String?) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        if let e = err, errorMsg == nil { errorMsg = e }
        lock.unlock()
        // publish 成功时稍等再断开，保证帧已刷出；其余立即断开
        let delay: Double = (err == nil && firstPayload == nil) ? 0.3 : 0.0
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.task?.cancel(with: .normalClosure, reason: nil)
            self?.sem?.signal()
        }
    }

    private func fail(_ err: String) { finish(err) }

    // MARK: - WebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        send(connectPacket())
        receiveLoop()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock(); let wasFinished = finished; lock.unlock()
        if !wasFinished { fail("连接被服务器关闭(code \(closeCode.rawValue))") }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let wasFinished = finished; lock.unlock()
        if !wasFinished {
            fail(error == nil ? "网络错误" : (error!.localizedDescription))
        }
    }

    // MARK: - 收包

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .data(let d):   self.handlePacket(d)
                case .string(let s): self.handlePacket(Data(s.utf8))
                @unknown default:    break
                }
            case .failure(let e):
                self.fail("接收失败: \(e.localizedDescription)")
            }
        }
    }

    private func handlePacket(_ d: Data) {
        guard d.count >= 2 else { receiveLoop(); return }
        switch d[0] >> 4 {
        case 2: // CONNACK
            if d.count >= 4 && d[3] == 0 {
                switch mode {
                case .publish(let p):
                    send(publishPacket(p))
                    send(Data([0xE0, 0x00])) // DISCONNECT
                    lock.lock(); firstPayload = nil; lock.unlock()
                    finish(nil)
                    return
                case .subscribe:
                    send(subscribePacket())
                }
            } else {
                fail("broker 拒绝连接(CONNACK)")
                return
            }
        case 9: // SUBACK
            break // 等 retained publish
        case 3: // PUBLISH
            if let payload = parsePublish(d) {
                if case .subscribe = mode {
                    lock.lock(); firstPayload = payload; lock.unlock()
                    send(Data([0xE0, 0x00])) // DISCONNECT
                    finish(nil)
                    return
                }
            }
        default:
            break
        }
        receiveLoop()
    }

    private func send(_ d: Data) {
        task?.send(.data(d)) { [weak self] err in
            if err != nil { self?.fail("发送失败: \(err!.localizedDescription)") }
        }
    }

    // MARK: - MQTT 编解码

    private func appendStr(_ s: String, to d: inout Data) {
        let b = Data(s.utf8)
        d.append(UInt8(b.count >> 8)); d.append(UInt8(b.count & 0xFF))
        d.append(b)
    }

    private static func varint(_ n: Int) -> Data {
        var out = Data(); var v = n
        repeat {
            var b = UInt8(v % 128); v /= 128
            if v > 0 { b |= 0x80 }
            out.append(b)
        } while v > 0
        return out
    }

    private func connectPacket() -> Data {
        var p = Data()
        appendStr("MQTT", to: &p)              // 协议名
        p.append(0x04)                          // level 4 (3.1.1)
        p.append(0x02)                          // clean session
        p.append(0x01); p.append(0x2C)          // keepalive 300s
        appendStr(clientID, to: &p)             // client id
        return Data([0x10]) + Self.varint(p.count) + p
    }

    private func subscribePacket() -> Data {
        var p = Data()
        p.append(0x00); p.append(0x01)          // packet id = 1
        appendStr(topic, to: &p)
        p.append(0x00)                          // QoS0
        return Data([0x82]) + Self.varint(p.count) + p
    }

    private func publishPacket(_ payload: Data) -> Data {
        var p = Data()
        appendStr(topic, to: &p)
        p.append(payload)
        return Data([0x31]) + Self.varint(p.count) + p   // QoS0 + retain
    }

    private func parsePublish(_ d: Data) -> Data? {
        // 跳过可变长度头
        var i = 1; var mul = 1; var len = 0
        while true {
            guard i < d.count else { return nil }
            let b = d[i]; i += 1
            len += Int(b & 0x7F) * mul; mul *= 128
            if b & 0x80 == 0 { break }
        }
        let end = i + len
        guard d.count >= end, i + 2 <= end else { return nil }
        let tlen = Int(d[i]) << 8 | Int(d[i + 1])
        let payloadStart = i + 2 + tlen
        guard payloadStart <= end else { return nil }
        return d.subdata(in: payloadStart..<end)   // QoS0 无 packet id
    }
}
