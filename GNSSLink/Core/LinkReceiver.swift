import Combine
import CoreBluetooth
import Darwin
import Foundation

/// iOS 接收端。
///
/// 两条链路同时能收：
///  - 局域网 UDP：绑定端口，等发送端把 LOC 帧发过来（复用 Android 端的协议）；
///  - 蓝牙 BLE：做 GATT server（peripheral），等发送端连过来写特征值。
///
/// 为什么要 BLE 做 peripheral：发送端是 Android 时，它扫我们；
/// 发送端是 iOS 时，它做 central 连我们。两种都能覆盖，因为 iOS 做 peripheral
/// 只要不进后台就行——接收端一般插着电放在车上，不算问题。
final class LinkReceiver: NSObject, ObservableObject {

    enum Mode: String, CaseIterable, Identifiable {
        case udp
        case ble

        var id: String { rawValue }
        var title: String { self == .udp ? "局域网" : "蓝牙" }
        var symbol: String { self == .udp ? "wifi" : "antenna.radiowaves.left.and.right" }
    }

    // MARK: - 对外状态

    @Published private(set) var running = false
    @Published private(set) var peerConnected = false
    @Published private(set) var peerName = ""
    @Published private(set) var frameCount = 0
    @Published private(set) var lastSid = ""
    @Published private(set) var blePoweredOn = false
    @Published private(set) var bleAdvertising = false

    /// 收到一帧合法定位。由 AppModel 接到注入器上。
    var onFrame: ((LocationFrame, String) -> Void)?
    var onLog: ((String) -> Void)?

    // MARK: - UDP

    private var fd: Int32 = -1
    private var udpThread: Thread?
    private var udpRunning = false
    private var listenPort: UInt16 = UInt16(LinkProtocol.defaultPort)
    private var expectedSid = LinkProtocol.defaultSid
    private var lastPeerAt: TimeInterval = 0
    private var beaconTimer: Timer?

    // MARK: - BLE

    private var peripheralManager: CBPeripheralManager?
    private var downlinkChar: CBMutableCharacteristic?
    private var uplinkChar: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var rxFragments: [UInt8: [Int: Data]] = [:]
    private var notifyQueue: [Data] = []

    private static let serviceUUID = CBUUID(string: "6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a02")
    private static let downlinkUUID = CBUUID(string: "6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a03")
    private static let uplinkUUID = CBUUID(string: "6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a04")
    private static let localName = "GNSSLink"
    private static let headerLength = 3

    // MARK: - 生命周期

    func start(mode: Mode, port: Int, sid: String) {
        stop()
        listenPort = UInt16(clamping: port)
        expectedSid = sid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? LinkProtocol.defaultSid : sid
        running = true
        frameCount = 0
        peerConnected = false
        peerName = ""

        switch mode {
        case .udp:
            startUdp()
        case .ble:
            startBle()
        }
    }

    func stop() {
        running = false
        stopUdp()
        stopBle()
        peerConnected = false
        peerName = ""
    }

    // MARK: - UDP 接收

    private func startUdp() {
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else {
            log("创建 socket 失败（errno \(errno)）")
            running = false
            return
        }

        // 允许地址复用，避免刚停就重启时 bind 失败
        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse,
                   socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = listenPort.bigEndian
        address.sin_addr.s_addr = in_addr_t(0)

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard bound == 0 else {
            log("绑定端口 \(listenPort) 失败（errno \(errno)），可能被占用")
            close(sock)
            running = false
            return
        }

        // 1 秒超时，让接收循环能周期性检查停止标志
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        fd = sock
        udpRunning = true

        let thread = Thread { [weak self] in self?.udpLoop() }
        thread.name = "gnsslink.recv.udp"
        thread.stackSize = 256 * 1024
        thread.start()
        udpThread = thread

        log("正在监听 UDP \(listenPort)，等待发送端…")

        // 安卓发送端可能已经启动了，而且它不会一直广播 WHO。
        // 我们主动往发现端口发 FIND，它收到会回 SEND，双方立刻握手。
        startFindBeacon()
    }

    /// 周期性往发现端口发 FIND，直到收到第一帧为止。
    ///
    /// 为什么需要：安卓发送端的 `SendService` 只在启动时和每 3 秒广播 WHO，
    /// 而它的 socket 绑在 `DISCOVERY_PORT` 上等回执。iOS 接收端如果不主动喊一声，
    /// 就只能干等它下一轮 WHO，中间可能有几秒空白。
    private func startFindBeacon() {
        beaconTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.udpRunning else { return }
            // 已经有帧在进来就不用再喊了
            if self.frameCount > 0 && self.lastPeerAt > 0 { return }
            self.sendFind()
        }
        RunLoop.main.add(timer, forMode: .common)
        beaconTimer = timer
    }

    private func sendFind() {
        // 用一个独立的临时 socket 发广播，发完就关。
        //
        // 为什么不复用监听 socket：广播是发给 255.255.255.255 的，
        // 本机会收到自己发的 FIND 并回一条 SEND 给自己，白跑一圈。
        // 用临时 socket 的话，对方的 SEND 回到这个 socket，直接随关闭丢掉。
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return }
        defer { close(sock) }

        var on: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))

        let body: [String: Any] = [
            "v": LinkProtocol.version,
            "t": LinkProtocol.tFind,
            "sid": expectedSid,
            "port": Int(listenPort),
            "name": "iPhone"
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return }

        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(LinkProtocol.defaultPort).bigEndian
        target.sin_addr.s_addr = inet_addr("255.255.255.255")

        _ = payload.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, base, payload.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func stopUdp() {
        udpRunning = false
        beaconTimer?.invalidate()
        beaconTimer = nil

        let sock = fd
        fd = -1
        if sock >= 0 { close(sock) }
        udpThread = nil
    }

    private func udpLoop() {
        let sock = fd
        guard sock >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: LinkProtocol.maxPacket)

        while udpRunning {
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
                let ip = String(cString: inet_ntoa(from.sin_addr))
                handle(data, reply: { replyData in
                    var target = from
                    _ = replyData.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return withUnsafePointer(to: &target) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                sendto(sock, base, replyData.count, 0, sa,
                                       socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                    return true
                }, from: ip)
            } else if received < 0 {
                let code = errno
                if code == EAGAIN || code == EWOULDBLOCK || code == EINTR { continue }
                if udpRunning { log("接收异常（errno \(code)）") }
                break
            }
        }
    }

    // MARK: - BLE 接收（GATT server）

    /// 为什么这里只做 Peripheral，不开 Central：
    ///
    /// 安卓发送端的蓝牙走的是**经典蓝牙 RFCOMM**（`BtSender.kt` 里的
    /// `createRfcommSocketToServiceRecord`），根本没有 BLE 角色。
    /// 所以 iOS 这边无论开 Central 还是 Peripheral，都不可能连上安卓发送端的蓝牙。
    ///
    /// 安卓那侧唯一的 BLE 实现是 `BleServer.kt`，而它是接收端（车机）用的 GATT Server。
    ///
    /// 结论：iOS 接收端的蓝牙只服务 iOS 发送端（Central → Peripheral 配对正确）。
    /// 想用蓝牙收安卓的定位，只能让安卓发送端补一个 BLE Central，
    /// 由它来连本类这个 GATT Server —— 与 `BleLink.swift` 完全对称。
    private func startBle() {
        // 传 false 关掉系统弹窗，自己在界面提示
        let manager = CBPeripheralManager(
            delegate: self,
            queue: .main,
            options: [CBPeripheralManagerOptionShowPowerAlertKey: false]
        )
        peripheralManager = manager
        log("正在启动蓝牙广播…")
    }

    private func stopBle() {
        peripheralManager?.stopAdvertising()
        peripheralManager?.removeAllServices()
        peripheralManager = nil
        downlinkChar = nil
        uplinkChar = nil
        subscribedCentrals.removeAll()
        rxFragments.removeAll()
        notifyQueue.removeAll()
        bleAdvertising = false
    }

    private func buildService() -> CBMutableService {
        // 下行：发送端写入定位帧
        let downlink = CBMutableCharacteristic(
            type: Self.downlinkUUID,
            properties: [.writeWithoutResponse, .write],
            value: nil,
            permissions: [.writeable]
        )

        // 上行：我们回 ACK / BEAT
        let uplink = CBMutableCharacteristic(
            type: Self.uplinkUUID,
            properties: [.notify],
            value: nil,
            permissions: [.readable]
        )

        downlinkChar = downlink
        uplinkChar = uplink

        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [downlink, uplink]
        return service
    }

    private func startAdvertising() {
        guard let manager = peripheralManager, manager.state == .poweredOn else { return }

        manager.removeAllServices()
        manager.add(buildService())

        manager.startAdvertising([
            // 服务 UUID 必须放主广播包，发送端才能扫到
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: Self.localName
        ])
        bleAdvertising = true
        log("蓝牙广播已开启，等待发送端连接")
    }

    // MARK: - 帧处理（UDP 与 BLE 共用）

    /// 解析一帧。UDP 和 BLE 收到的都是同样的 NDJSON，
    /// 拼包、校验房间码、回 ACK 全在这里统一处理。
    private func handle(_ data: Data,
                        reply: ((Data) -> Bool)?,
                        from peer: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        let type = object["t"] as? String ?? ""
        let sid = object["sid"] as? String ?? ""

        switch type {
        case LinkProtocol.tWho:
            // 发送端在找接收端，回一个 HERE 让它记住我们。
            // port 必须带上：安卓的 adoptPeer 用它当业务端口，缺了会退回来包源端口，
            // 而源端口是本机临时端口，对方回心跳会打到空气里。
            let here: [String: Any] = [
                "v": LinkProtocol.version,
                "t": LinkProtocol.tHere,
                "sid": expectedSid,
                "port": Int(listenPort),
                "name": "iPhone"
            ]
            if let payload = try? JSONSerialization.data(withJSONObject: here) {
                _ = reply?(payload)
            }
            log("收到 \(peer) 的探测请求")

        case LinkProtocol.tFind:
            // 安卓接收端/发送端主动找人。回 SEND 告知我们的端口。
            guard sid.isEmpty || sid == expectedSid else { return }
            let send: [String: Any] = [
                "v": LinkProtocol.version,
                "t": LinkProtocol.tSend,
                "sid": expectedSid,
                "port": Int(listenPort),
                "name": "iPhone"
            ]
            if let payload = try? JSONSerialization.data(withJSONObject: send) {
                _ = reply?(payload)
            }
            log("收到 \(peer) 的主动发现")

        case LinkProtocol.tSat:
            // 卫星快照只用于界面展示，不参与定位注入
            break

        case LinkProtocol.tLoc:
            guard sid == expectedSid else {
                // 房间码不匹配，回 BYE 让对方知道
                let bye: [String: Any] = [
                    "v": LinkProtocol.version,
                    "t": LinkProtocol.tBye,
                    "sid": expectedSid,
                    "msg": "房间码不匹配"
                ]
                if let payload = try? JSONSerialization.data(withJSONObject: bye) {
                    _ = reply?(payload)
                }
                return
            }

            guard let frame = Self.decodeFrame(object) else {
                log("定位帧字段不完整，已丢弃")
                return
            }

            frameCount += 1
            lastSid = sid
            markPeerAlive(peer)
            onFrame?(frame, sid)

            // 回 ACK，带上对方的时间戳用于算 RTT
            let ack: [String: Any] = [
                "v": LinkProtocol.version,
                "t": LinkProtocol.tAck,
                "sid": expectedSid,
                "echo": object["tms"] ?? 0
            ]
            if let payload = try? JSONSerialization.data(withJSONObject: ack) {
                _ = reply?(payload)
            }

        case LinkProtocol.tBeat:
            markPeerAlive(peer)

        default:
            break
        }
    }

    private func log(_ text: String) {
        onLog?(text)
    }

    private func markPeerAlive(_ peer: String) {
        lastPeerAt = Date().timeIntervalSince1970
        // 已经握手成功，不用再喊 FIND 了
        if let timer = beaconTimer, timer.isValid {
            timer.invalidate()
            beaconTimer = nil
        }
        if !peerConnected || peerName != peer {
            peerConnected = true
            peerName = peer
            log("发送端已连接：\(peer)")
        }
    }

    /// 把 JSON 字典还原成 LocationFrame。字段名与 Android 端一致。
    private static func decodeFrame(_ object: [String: Any]) -> LocationFrame? {
        func number(_ key: String) -> Double? {
            (object[key] as? NSNumber)?.doubleValue
        }
        guard let lat = number("lat"), let lon = number("lon") else { return nil }

        return LocationFrame(
            lat: lat,
            lon: lon,
            altitude: number("alt") ?? 0,
            accuracy: number("acc") ?? 10,
            speed: number("spd") ?? 0,
            bearing: number("brg") ?? 0,
            verticalAccuracy: number("vacc") ?? 0,
            speedAccuracy: number("sacc") ?? 0,
            bearingAccuracy: number("bacc") ?? 0,
            timeMs: Int64(number("tms") ?? 0),
            srcAgeMs: Int64(number("age") ?? 0)
        )
    }
}

// MARK: - CBPeripheralManagerDelegate

extension LinkReceiver: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            blePoweredOn = true
            log("蓝牙已就绪")
            if running {
                startAdvertising()
            }

        case .poweredOff:
            blePoweredOn = false
            bleAdvertising = false
            log("蓝牙已关闭")

        case .unauthorized:
            blePoweredOn = false
            log("蓝牙权限被拒绝，请到设置里开启")

        case .unsupported:
            blePoweredOn = false
            log("此设备不支持蓝牙")

        default:
            break
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didAdd service: CBService,
                           error: Error?) {
        if let error {
            log("添加服务失败：\(error.localizedDescription)")
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager,
                                              error: Error?) {
        if let error {
            bleAdvertising = false
            log("广播失败：\(error.localizedDescription)")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager,
                           central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        if characteristic.uuid == Self.uplinkUUID {
            if !subscribedCentrals.contains(where: { $0.identifier == central.identifier }) {
                subscribedCentrals.append(central)
            }
            peerConnected = true
            peerName = central.identifier.uuidString.prefix(8).description
            log("发送端已订阅，可以回 ACK 了")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager,
                           central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
        if subscribedCentrals.isEmpty {
            peerConnected = false
            peerName = ""
            log("发送端已断开")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager,
                           didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            guard request.characteristic.uuid == Self.downlinkUUID,
                  let value = request.value else { continue }

            // 必须回响应，否则发送端会一直等
            peripheral.respond(to: request, withResult: .success)
            handleBlePacket(value)
        }
    }

    /// BLE 分片重组。头 3 字节是 frameId / index / total，
    /// 与 iOS 发送端、Android BleCodec 完全一致。
    private func handleBlePacket(_ packet: Data) {
        guard packet.count > Self.headerLength else { return }

        let id = packet[0]
        let index = Int(packet[1])
        let total = Int(packet[2])
        guard total > 0 else { return }

        let payload = packet.subdata(in: Self.headerLength..<packet.count)

        if total == 1 {
            deliverBle(payload)
            return
        }

        var bucket = rxFragments[id] ?? [:]
        bucket[index] = payload

        guard bucket.count == total else {
            rxFragments[id] = bucket
            // 只留最近 8 帧，丢片时不至于内存一直涨
            if rxFragments.count > 8 { rxFragments.removeAll() }
            return
        }

        var assembled = Data()
        for i in 0..<total {
            guard let piece = bucket[i] else { return }
            assembled.append(piece)
        }
        rxFragments.removeValue(forKey: id)
        deliverBle(assembled)
    }

    private func deliverBle(_ json: Data) {
        handle(json, reply: { [weak self] replyData in
            self?.notifyCentrals(replyData) ?? false
        }, from: "蓝牙发送端")
    }

    /// 通过 Notify 把 ACK 回给发送端。同样要分片。
    @discardableResult
    private func notifyCentrals(_ data: Data) -> Bool {
        guard let manager = peripheralManager,
              let uplink = uplinkChar,
              !subscribedCentrals.isEmpty else { return false }

        // iOS 的 BLE 单包上限按 180 保守取，减去 3 字节头
        let chunk = 177
        let total = (data.count + chunk - 1) / chunk
        guard total > 0, total <= 255 else { return false }

        var sent = false
        for index in 0..<total {
            let start = index * chunk
            let end = min(start + chunk, data.count)
            var packet = Data([0, UInt8(index), UInt8(total)])
            packet.append(data[start..<end])

            for central in subscribedCentrals {
                if manager.updateValue(packet, for: uplink, onSubscribedCentrals: [central]) {
                    sent = true
                }
            }
        }
        return sent
    }
}
