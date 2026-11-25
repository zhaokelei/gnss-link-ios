import Foundation
import Darwin

/// 局域网 UDP 链路：发 LOC、收 ACK / BEAT，负责探活与 RTT 统计。
///
/// 为什么 iOS 只能单播、不能广播：
/// 从 iOS 14 起，发送 UDP 广播 / 组播必须带 `com.apple.developer.networking.multicast` 授权，
/// 要向 Apple 单独申请。单播只触发「本地网络」权限，普通 App 直接可用，
/// 所以这里沿用 Android 端「手动指定接收端 IP」的模式。
final class UdpLink {

    /// 在线状态变化
    var onOnlineChanged: ((Bool) -> Void)?
    /// 往返延迟（毫秒）
    var onRtt: ((Int) -> Void)?
    var onLog: ((String) -> Void)?
    /// 收到任意回执，用于统计收包数
    var onReceive: (() -> Void)?

    private var fd: Int32 = -1
    private var running = false
    private let stateLock = NSLock()

    private var resolvedHost = ""
    private var targetPort: UInt16 = UInt16(LinkProtocol.defaultPort)
    private var sid = LinkProtocol.defaultSid
    private var seq: Int64 = 0

    private var online = false
    private var lastPeerAt: TimeInterval = 0
    private var lastWhoAt: TimeInterval = 0

    private var timer: Timer?
    private var lastErrorText = ""

    var isOnline: Bool { online }

    // MARK: - 生命周期

    @discardableResult
    func start(host: String, port: Int, sid: String, localPort: Int) -> Bool {
        stop()

        guard let ip = Self.resolveIPv4(host) else {
            log("地址解析失败：\(host)")
            return false
        }
        resolvedHost = ip
        targetPort = UInt16(clamping: port)
        self.sid = sid
        seq = 0
        online = false
        lastPeerAt = 0
        lastWhoAt = 0

        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else {
            log("创建 socket 失败（errno \(errno)）")
            return false
        }

        // 优先绑定固定端口：接收端会把回执发回来源端口，固定端口便于抓包与排查
        var bound = false
        for candidate in [localPort, 0] {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(clamping: candidate).bigEndian)
            address.sin_addr.s_addr = in_addr_t(0)
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 {
                bound = true
                break
            }
        }

        guard bound else {
            close(sock)
            log("绑定本地端口失败（\(localPort) 可能被占用）")
            return false
        }

        // recvfrom 是阻塞调用，用超时让它能周期性检查停止标志
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        fd = sock
        setRunning(true)

        let thread = Thread { [weak self] in self?.receiveLoop() }
        thread.name = "gnsslink.udp.rx"
        thread.stackSize = 256 * 1024
        thread.start()

        // 立刻播一次 WHO：接收端会记住我们，界面也能尽快显示「已连接」
        sendWho()

        let ticker = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(ticker, forMode: .common)
        timer = ticker

        log("链路已启动 → \(ip):\(port)，房间码 \(sid)")
        return true
    }

    func stop() {
        setRunning(false)
        timer?.invalidate()
        timer = nil

        let sock = fd
        fd = -1
        if sock >= 0 {
            close(sock)
        }

        if online {
            online = false
            onOnlineChanged?(false)
        }
    }

    // MARK: - 发送

    /// 发送一帧定位。
    ///
    /// 即使还没收到 HERE 也照发：接收端收到 LOC 就会记住来源地址并立刻注入，
    /// 先发帧能省掉一次握手往返。
    @discardableResult
    func send(_ frame: LocationFrame) -> Bool {
        guard isRunning else { return false }
        seq += 1
        guard let data = frame.jsonData(sid: sid, seq: seq) else { return false }
        return transmit(data)
    }

    private func sendWho() {
        lastWhoAt = Date().timeIntervalSince1970
        let object: [String: Any] = [
            "v": LinkProtocol.version,
            "t": LinkProtocol.tWho,
            "sid": sid,
            "name": "iPhone"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        transmit(data)
    }

    @discardableResult
    private func transmit(_ data: Data) -> Bool {
        let sock = fd
        guard sock >= 0 else { return false }
        guard data.count <= LinkProtocol.maxPacket else {
            errorOnce("单包超过 \(LinkProtocol.maxPacket) 字节，已丢弃")
            return false
        }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = targetPort.bigEndian
        address.sin_addr.s_addr = inet_addr(resolvedHost)

        let sent = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, base, data.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        if sent < 0 {
            errorOnce("发送失败（errno \(errno)）")
        }
        return sent >= 0
    }

    // MARK: - 接收

    private func receiveLoop() {
        let sock = fd
        guard sock >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: LinkProtocol.maxPacket)

        while isRunning {
            var from = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)

            let received = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &from) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(sock, base, raw.count, 0, sa, &fromLength)
                    }
                }
            }

            if received > 0 {
                let data = Data(buffer[0..<received])
                handle(data)
            } else if received < 0 {
                let code = errno
                // 超时属于正常轮询，继续判断停止标志
                if code == EAGAIN || code == EWOULDBLOCK || code == EINTR { continue }
                if isRunning { errorOnce("接收异常（errno \(code)）") }
                break
            }
        }
    }

    private func handle(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        let type = object["t"] as? String ?? ""
        let now = Date().timeIntervalSince1970

        switch type {
        case LinkProtocol.tHere, LinkProtocol.tAck, LinkProtocol.tBeat:
            // 房间码不一致的回执不认，避免同网段跑多个实例时串台
            if let echoSid = object["sid"] as? String, echoSid != sid { return }

            lastPeerAt = now
            if !online {
                online = true
                onOnlineChanged?(true)
                log("接收端已应答，链路建立")
            }
            onReceive?()

            if type == LinkProtocol.tAck,
               let echo = (object["echo"] as? NSNumber)?.int64Value, echo > 0 {
                let rtt = Int(now * 1000) - Int(echo)
                if rtt >= 0 && rtt < 5000 {
                    onRtt?(rtt)
                }
            }

        case LinkProtocol.tBye:
            log("接收端拒绝：\(object["msg"] as? String ?? "房间码不匹配")")

        default:
            break
        }
    }

    // MARK: - 探活

    private func tick() {
        guard isRunning else { return }
        let now = Date().timeIntervalSince1970

        if online && now - lastPeerAt > 6 {
            online = false
            onOnlineChanged?(false)
            log("接收端 6 秒无回执，标记为离线")
        }

        if !online && now - lastWhoAt >= 2 {
            sendWho()
        }
    }

    // MARK: - 工具

    private var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    private func setRunning(_ value: Bool) {
        stateLock.lock()
        running = value
        stateLock.unlock()
    }

    /// 支持填点分 IPv4，也支持局域网主机名（如 mac.lan）
    private static func resolveIPv4(_ host: String) -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if inet_addr(trimmed) != in_addr_t.max {
            return trimmed
        }

        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_INET,
            ai_socktype: SOCK_DGRAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(trimmed, nil, &hints, &result) == 0, let list = result else {
            return nil
        }
        defer { freeaddrinfo(result) }

        var cursor: UnsafeMutablePointer<addrinfo>? = list
        while let node = cursor {
            if let address = node.pointee.ai_addr {
                let text = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    String(cString: inet_ntoa(sin.pointee.sin_addr))
                }
                if !text.isEmpty { return text }
            }
            cursor = node.pointee.ai_next
        }
        return nil
    }

    private func errorOnce(_ message: String) {
        guard message != lastErrorText else { return }
        lastErrorText = message
        log(message)
    }

    private func log(_ message: String) {
        onLog?(message)
    }

    deinit {
        stop()
    }
}
