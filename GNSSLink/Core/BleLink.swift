import Combine
import CoreBluetooth
import Foundation

/// BLE 链路的 UUID 定义，与 Android 端 `BleServer.kt` 必须逐字一致。
///
/// 服务 UUID 故意复用 Android 端 RFCOMM 用的那个：UUID 在不同传输层是
/// 独立命名空间，复用能让 Android 端少加一个常量，也便于一眼认出是同一产品。
enum BleProtocol {

    static let service = CBUUID(string: "6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a02")

    /// iOS → Android：定位帧 / 心跳，Write Without Response
    static let downlink = CBUUID(string: "6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a03")

    /// Android → iOS：ACK / BEAT，Notify
    static let uplink = CBUUID(string: "6f1d2c3a-8e4b-4a57-9c21-7d3f5b8e9a04")

    /// 广播里的本地名，扫描时作为兜底过滤条件
    static let localName = "GNSSLink"

    /// 分片头长度：[frameId][index][total] 共 3 字节
    static let headerLength = 3
}

/// 扫描到的一台接收端
struct BlePeer: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
}

/// BLE 发送链路。
///
/// 为什么必须走 BLE：iOS 没有经典蓝牙 SPP / RFCOMM 的公开 API，
/// `listenUsingRfcommWithServiceRecord` 那套在 iOS 上不存在，MFi 又只对认证配件开放。
///
/// 为什么角色固定为 central：iOS 当 peripheral 时一进后台广播就停，
/// Android 那边再也搜不到它。做 central 配上 bluetooth-central 后台模式
/// 才能锁屏后继续收数据。代价是 Android 端必须提供一个 GATT server。
///
/// 分片原因：BLE 单包默认只有 20 字节有效载荷，一帧 LOC JSON 约 200 字节。
/// 这里用 3 字节头做序号 + 索引 + 总数，接收端拼回完整 JSON 后走与 UDP 完全相同的解析。
final class BleLink: NSObject, ObservableObject {

    // MARK: - 对外回调

    var onLog: ((String) -> Void)?
    var onOnlineChanged: ((Bool) -> Void)?
    var onRtt: ((Int) -> Void)?
    var onReceive: (() -> Void)?

    // MARK: - 对外状态

    @Published private(set) var scanning = false
    @Published private(set) var peers: [BlePeer] = []
    @Published private(set) var peerName = ""
    @Published private(set) var connected = false
    @Published private(set) var mtu = 0
    @Published private(set) var lastError = ""
    /// 已选中的设备名，用于主界面显示
    @Published private(set) var selectedName = ""
    /// 蓝牙适配器状态，false 时界面上给提示
    @Published private(set) var poweredOn = false

    // MARK: - 内部

    private var central: CBCentralManager!
    private var target: CBPeripheral?
    private var downlinkChar: CBCharacteristic?
    private var uplinkChar: CBCharacteristic?

    private var sid = LinkProtocol.defaultSid
    private var seq: Int64 = 0
    private var frameId: UInt8 = 0

    /// 待发送分片队列。新帧到来直接覆盖，避免旧帧积压拖慢车机上的蓝点
    private var pending: [Data] = []
    /// 正在发送中的帧号，用于区分「已开始发」和「还没发」
    private var inflightFrameId: UInt8?
    /// 排队等待的下一帧（只留最新一帧，中间的直接丢）
    private var queuedFrame: [Data]?
    private var queuedFrameId: UInt8?
    /// 最近一次发送的完整帧，接收端要求补发时用它
    private var lastFrameData: Data?
    /// 接收分片缓存：frameId -> (index -> payload)
    private var rxFragments: [UInt8: [Int: Data]] = [:]

    private var scanTimer: Timer?
    private var reconnectWork: DispatchWorkItem?
    private var wantsConnection = false
    private var preferredId: UUID?
    private var lastErrorText = ""

    private static let savedKey = "gnsslink.blePeerId"

    // MARK: - 生命周期

    override init() {
        super.init()
        // 传 false 关掉系统自带的「蓝牙已关闭」弹窗，我们自己在界面里提示
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
        if let text = UserDefaults.standard.string(forKey: Self.savedKey),
           let uuid = UUID(uuidString: text) {
            preferredId = uuid
            selectedName = "上次的设备"
        }
    }

    /// 开始连接并发送。sid 用于接收端校验房间码。
    func start(sid: String) {
        self.sid = sid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? LinkProtocol.defaultSid : sid
        seq = 0
        frameId = 0
        wantsConnection = true

        guard central.state == .poweredOn else {
            log("蓝牙还没就绪，等系统回调")
            return
        }
        ensureConnection()
    }

    func stop() {
        wantsConnection = false
        reconnectWork?.cancel()
        reconnectWork = nil
        stopScan()
        if let target {
            central.cancelPeripheralConnection(target)
        }
        resetConnection()
    }

    // MARK: - 扫描

    func startScan() {
        guard central.state == .poweredOn else {
            lastError = "蓝牙不可用，请先打开蓝牙"
            log("扫描中止：蓝牙未就绪")
            return
        }
        peers = []
        scanning = true
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        scanTimer?.invalidate()
        let timer = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
            self?.stopScan()
        }
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
        log("开始扫描蓝牙接收端…")
    }

    func stopScan() {
        scanTimer?.invalidate()
        scanTimer = nil
        guard scanning else { return }
        scanning = false
        central.stopScan()
        log(peers.isEmpty ? "扫描结束：没找到设备" : "扫描结束：发现 \(peers.count) 台")
    }

    func connect(_ peer: BlePeer) {
        guard let peripheral = knownPeripheral(peer.id) else {
            // 还没被系统缓存过，先扫一下再连
            startScan()
            log("设备尚未缓存，请稍后重试")
            return
        }
        connect(peripheral)
    }

    /// 直接按 identifier 重连，用于启动时自动恢复上次的设备
    private func connect(_ peripheral: CBPeripheral) {
        stopScan()
        reconnectWork?.cancel()
        reconnectWork = nil

        target?.delegate = nil
        target = peripheral
        peripheral.delegate = self

        preferredId = peripheral.identifier
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedKey)
        if let name = peripheral.name, !name.isEmpty {
            selectedName = name
        } else if selectedName.isEmpty {
            selectedName = "接收端"
        }

        central.connect(peripheral, options: nil)
        log("正在连接 \(selectedName)…")
    }

    private func knownPeripheral(_ id: UUID) -> CBPeripheral? {
        if let target, target.identifier == id { return target }
        return central.retrievePeripherals(withIdentifiers: [id]).first
    }

    private func ensureConnection() {
        guard wantsConnection, central.state == .poweredOn else { return }
        if let target, target.state == .connected || target.state == .connecting { return }

        if let id = preferredId,
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(known)
        } else {
            // 没有记录就进入扫描，等用户从列表里选
            startScan()
        }
    }

    private func scheduleReconnect() {
        reconnectWork?.cancel()
        guard wantsConnection else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantsConnection else { return }
            self.ensureConnection()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func resetConnection() {
        downlinkChar = nil
        uplinkChar = nil
        pending.removeAll()
        queuedFrame = nil
        queuedFrameId = nil
        inflightFrameId = nil
        rxFragments.removeAll()
        mtu = 0
        peerName = ""
        if connected {
            connected = false
            onOnlineChanged?(false)
        }
    }

    // MARK: - 发送

    /// 发送一帧定位。未连接时返回 false，不阻塞调用方。
    @discardableResult
    func send(_ frame: LocationFrame) -> Bool {
        guard connected, let target, let char = downlinkChar else { return false }
        seq += 1
        guard let data = frame.jsonData(sid: sid, seq: seq) else { return false }

        frameId &+= 1
        lastFrameData = data
        let packets = fragment(data, frameId: frameId, char: char, peripheral: target)
        guard !packets.isEmpty else { return false }

        // 关键：不能整体覆盖 pending。
        // 一帧 200 字节拆成 2 片，如果第 1 片已发出、第 2 片还在队列里时新帧到来，
        // 覆盖会让第 2 片永久丢失 —— 接收端拼不齐，那一帧等于没收到。
        // 连续丢几帧，接收端就会报「N 秒没有新的定位帧」。
        //
        // 正确做法：丢弃「尚未开始发」的旧帧，但保留正在发送中的那一帧剩余分片。
        // 用 frameId 区分：队列里只允许存在一个未完成的帧。
        if let inflightId = inflightFrameId, inflightId != frameId {
            // 旧帧还有残片没发完，先留着让它发完；新帧排队等下一轮
            queuedFrame = packets
            queuedFrameId = frameId
        } else {
            pending.append(contentsOf: packets)
            inflightFrameId = frameId
        }

        pump()
        return true
    }

    private func fragment(_ data: Data, frameId: UInt8,
                          char: CBCharacteristic, peripheral: CBPeripheral) -> [Data] {
        let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
        let chunk = max(1, limit - BleProtocol.headerLength)
        let total = (data.count + chunk - 1) / chunk

        guard total > 0, total <= 255 else {
            errorOnce("单帧 \(data.count) 字节超出分片上限")
            return []
        }

        var packets: [Data] = []
        packets.reserveCapacity(total)
        for index in 0..<total {
            let start = index * chunk
            let end = min(start + chunk, data.count)
            var packet = Data([frameId, UInt8(index), UInt8(total)])
            packet.append(data[start..<end])
            packets.append(packet)
        }
        return packets
    }

    /// 逐包推送。控制器缓冲区满时靠 `peripheralIsReady` 回调续上。
    private func pump() {
        guard let target, target.state == .connected,
              let char = downlinkChar else { return }
        guard target.canSendWriteWithoutResponse else { return }

        if pending.isEmpty {
            // 当前帧发完了，把排队的最新帧接上
            inflightFrameId = nil
            if let next = queuedFrame, let nextId = queuedFrameId {
                pending = next
                queuedFrame = nil
                queuedFrameId = nil
                inflightFrameId = nextId
            } else {
                return
            }
        }

        let packet = pending.removeFirst()
        target.writeValue(packet, for: char, type: .withoutResponse)

        if !pending.isEmpty {
            // 让出一轮 RunLoop，避免一口气写空队列把控制器缓冲区打爆
            DispatchQueue.main.async { [weak self] in self?.pump() }
        } else if queuedFrame != nil {
            DispatchQueue.main.async { [weak self] in self?.pump() }
        }
    }

    // MARK: - 接收

    private func handleIncoming(_ data: Data) {
        guard data.count > BleProtocol.headerLength else { return }

        let id = data[0]
        let index = Int(data[1])
        let total = Int(data[2])
        guard total > 0 else { return }

        let payload = data.subdata(in: BleProtocol.headerLength..<data.count)

        if total == 1 {
            parse(payload)
            return
        }

        var bucket = rxFragments[id] ?? [:]
        bucket[index] = payload

        guard bucket.count == total else {
            rxFragments[id] = bucket
            // 只留最近几帧，防止丢片导致内存一直涨
            if rxFragments.count > 8 { rxFragments.removeAll() }
            return
        }

        var assembled = Data()
        for i in 0..<total {
            guard let piece = bucket[i] else { return }
            assembled.append(piece)
        }
        rxFragments.removeValue(forKey: id)
        parse(assembled)
    }

    private func parse(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        let type = object["t"] as? String ?? ""
        let now = Date().timeIntervalSince1970

        switch type {
        case LinkProtocol.tAck, LinkProtocol.tBeat, LinkProtocol.tHere:
            // 房间码对不上的回执不认，避免旁边有别的实例时串台
            if let echoSid = object["sid"] as? String, echoSid != sid { return }
            onReceive?()

            // 接收端 4 秒没收到定位帧时会发 BEAT 要求补发。
            // 这里必须真的重发一次最新帧，否则接收端会一直停在旧坐标。
            if type == LinkProtocol.tBeat {
                resendLatest()
            }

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

    /// 重发最近一帧。用新的 frameId，避免接收端把它当成重复帧丢掉。
    private func resendLatest() {
        guard let target, target.state == .connected,
              let char = downlinkChar,
              let data = lastFrameData else { return }

        frameId &+= 1
        let packets = fragment(data, frameId: frameId, char: char, peripheral: target)
        guard !packets.isEmpty else { return }

        // 补发优先级最高：直接插到队首，但不动正在发送中的帧
        if inflightFrameId == nil {
            pending.insert(contentsOf: packets, at: 0)
            inflightFrameId = frameId
        } else {
            queuedFrame = packets
            queuedFrameId = frameId
        }
        pump()
        log("接收端请求补发，已重发最新帧")
    }

    // MARK: - 工具

    private func errorOnce(_ message: String) {
        guard message != lastErrorText else { return }
        lastErrorText = message
        log(message)
    }

    private func log(_ message: String) {
        onLog?(message)
    }

    deinit {
        scanTimer?.invalidate()
        reconnectWork?.cancel()
    }
}

// MARK: - CBCentralManagerDelegate

extension BleLink: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            poweredOn = true
            log("蓝牙已就绪")
            if wantsConnection { ensureConnection() }

        case .poweredOff:
            poweredOn = false
            lastError = "蓝牙已关闭"
            log("蓝牙已关闭，请在控制中心打开")
            resetConnection()

        case .unauthorized:
            poweredOn = false
            lastError = "蓝牙权限被拒绝"
            log("蓝牙权限被拒绝：设置 → 隐私与安全性 → 蓝牙")
            resetConnection()

        case .unsupported:
            poweredOn = false
            lastError = "此设备不支持蓝牙"
            log("此设备不支持 BLE")

        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {

        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = localName ?? peripheral.name ?? ""

        // 优先认服务 UUID；有些机型广播里塞不下 UUID，退回用名字前缀兜底
        let matched = services.contains(BleProtocol.service)
            || name.uppercased().hasPrefix("GNSS")
        guard matched else { return }

        let display = name.isEmpty ? "未命名接收端" : name
        let peer = BlePeer(id: peripheral.identifier, name: display, rssi: RSSI.intValue)

        if let index = peers.firstIndex(where: { $0.id == peer.id }) {
            // 只更新信号强度：每帧都替换整个元素会让列表不停重建、闪
            guard peers[index].rssi != peer.rssi else { return }
            peers[index] = peer
        } else {
            peers.append(peer)
            log("发现设备：\(display)")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("已连接，正在发现服务…")
        peripheral.discoverServices([BleProtocol.service])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        log("连接失败：\(error?.localizedDescription ?? "未知原因")")
        resetConnection()
        scheduleReconnect()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if let error {
            log("蓝牙断开：\(error.localizedDescription)")
        } else {
            log("蓝牙连接已断开")
        }
        resetConnection()
        scheduleReconnect()
    }
}

// MARK: - CBPeripheralDelegate

extension BleLink: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            log("发现服务失败：\(error?.localizedDescription ?? "无服务")")
            return
        }
        guard let service = services.first(where: { $0.uuid == BleProtocol.service }) else {
            log("设备上没有 GNSS Link 服务，可能不是接收端")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(
            [BleProtocol.downlink, BleProtocol.uplink], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil, let list = service.characteristics else { return }

        for characteristic in list {
            switch characteristic.uuid {
            case BleProtocol.downlink:
                downlinkChar = characteristic
            case BleProtocol.uplink:
                uplinkChar = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            default:
                break
            }
        }

        if downlinkChar == nil {
            log("缺少下行特征值，无法发送定位")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == BleProtocol.uplink else { return }

        if let error {
            log("订阅上行通知失败：\(error.localizedDescription)")
            return
        }
        guard downlinkChar != nil else { return }

        mtu = peripheral.maximumWriteValueLength(for: .withoutResponse)
        peerName = peripheral.name ?? selectedName
        connected = true
        onOnlineChanged?(true)
        log("BLE 链路已建立 · \(peerName) · 单包 \(mtu) 字节")
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == BleProtocol.uplink,
              let data = characteristic.value else { return }
        handleIncoming(data)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pump()
    }
}
