import Combine
import CoreLocation
import Foundation

struct LogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let text: String

    var timestamp: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: time)
    }
}

/// 全局状态机：把定位、链路、保活三块拼起来，并把结果喂给 SwiftUI。
final class AppModel: ObservableObject {

    // MARK: - 可配置项（持久化）

    @Published var host: String { didSet { defaults.set(host, forKey: Key.host) } }
    @Published var port: Int { didSet { defaults.set(port, forKey: Key.port) } }
    @Published var sid: String { didSet { defaults.set(sid, forKey: Key.sid) } }
    @Published var localPort: Int { didSet { defaults.set(localPort, forKey: Key.localPort) } }
    @Published var keepAudioOn: Bool { didSet { defaults.set(keepAudioOn, forKey: Key.keepAudio) } }

    /// 传输方式：局域网 UDP 或蓝牙 BLE
    @Published var mode: LinkMode {
        didSet {
            defaults.set(mode.rawValue, forKey: Key.mode)
            // 切换链路时如果正在共享，直接换一条通道继续，用户不用手动停再开
            if running, oldValue != mode { restartLink() }
        }
    }

    /// 角色：发送端（采集本机 GPS 发出去）或接收端（收别人的坐标注入系统）
    @Published var role: AppRole {
        didSet {
            defaults.set(role.rawValue, forKey: Key.role)
            if running { stop() }
        }
    }

    // MARK: - 运行状态

    @Published private(set) var running = false
    @Published private(set) var online = false
    @Published private(set) var lat = 0.0
    @Published private(set) var lon = 0.0
    @Published private(set) var accuracy = 0.0
    @Published private(set) var altitude = 0.0
    @Published private(set) var speed = 0.0
    @Published private(set) var bearing = 0.0
    @Published private(set) var fixCount = 0
    @Published private(set) var txCount = 0
    @Published private(set) var rxCount = 0
    @Published private(set) var rttMs = -1
    @Published private(set) var fixAgeMs: Int64 = -1
    @Published private(set) var rateHz = 0
    @Published private(set) var authStatus: CLAuthorizationStatus = .notDetermined
    /// 接收端：最近一次发送端广播的房间码
    @Published private(set) var lastRemoteSid = ""

    @Published private(set) var logs: [LogEntry] = []

    // MARK: - 依赖

    private let defaults = UserDefaults.standard
    private let link = UdpLink()
    let ble = BleLink()
    let receiver = LinkReceiver()
    let injector = LocationInjector()
    private let engine = LocationEngine()
    private let audio = KeepAliveAudio()

    private var refreshTimer: Timer?
    private var lastFixDate: Date?
    private var lastBaseAgeMs: Int64 = 0
    private var lastRateCount = 0
    private var bag = Set<AnyCancellable>()

    /// 最近一帧定位，用于「没有新回调时按固定节奏重发」。
    /// CoreLocation 是事件驱动的：坐标不变就不回调，车停着时可能几十秒没有新帧，
    /// 接收端会判定链路断了。靠这个缓存把最后一帧按 1Hz 续发出去。
    private var lastFrame: LocationFrame?
    private var lastFrameAt: Date?
    private var heartbeatTimer: Timer?

    private enum Key {
        static let host = "gnsslink.host"
        static let port = "gnsslink.port"
        static let sid = "gnsslink.sid"
        static let localPort = "gnsslink.localPort"
        static let keepAudio = "gnsslink.keepAudio"
        static let mode = "gnsslink.linkMode"
        static let role = "gnsslink.role"
    }

    // MARK: - 初始化

    init() {
        let environment = ProcessInfo.processInfo.environment

        // 允许用环境变量预填接收端地址，CI 截图时用得上
        host = environment["GNSSLINK_HOST"] ?? defaults.string(forKey: Key.host) ?? ""

        let savedPort = defaults.integer(forKey: Key.port)
        port = savedPort == 0 ? LinkProtocol.defaultPort : savedPort

        let savedLocalPort = defaults.integer(forKey: Key.localPort)
        localPort = savedLocalPort == 0 ? LinkProtocol.defaultLocalPort : savedLocalPort

        sid = defaults.string(forKey: Key.sid) ?? LinkProtocol.defaultSid

        if let saved = defaults.string(forKey: Key.mode),
           let savedMode = LinkMode(rawValue: saved) {
            mode = savedMode
        } else {
            mode = .wifi
        }
        // 允许用环境变量强制指定链路，CI 截图时用得上
        if let forced = environment["GNSSLINK_MODE"],
           let forcedMode = LinkMode(rawValue: forced) {
            mode = forcedMode
        }

        if let savedRole = defaults.string(forKey: Key.role),
           let parsed = AppRole(rawValue: savedRole) {
            role = parsed
        } else {
            role = .sender
        }
        if let forcedRole = environment["GNSSLINK_ROLE"],
           let parsedRole = AppRole(rawValue: forcedRole) {
            role = parsedRole
        }

        if let audioFlag = defaults.object(forKey: Key.keepAudio) as? Bool {
            keepAudioOn = audioFlag
        } else {
            keepAudioOn = true
        }

        wire()
    }

    private func wire() {
        link.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        link.onOnlineChanged = { [weak self] value in
            DispatchQueue.main.async { self?.online = value }
        }
        link.onRtt = { [weak self] value in
            DispatchQueue.main.async { self?.rttMs = value }
        }
        link.onReceive = { [weak self] in
            DispatchQueue.main.async { self?.rxCount += 1 }
        }

        ble.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        ble.onOnlineChanged = { [weak self] value in
            DispatchQueue.main.async { self?.online = value }
        }
        ble.onRtt = { [weak self] value in
            DispatchQueue.main.async { self?.rttMs = value }
        }
        ble.onReceive = { [weak self] in
            DispatchQueue.main.async { self?.rxCount += 1 }
        }

        // ble 是独立的 ObservableObject，界面观察的是 AppModel，
        // 这里把它的变化转发过来，否则连接状态、MTU 不会刷新
        ble.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)

        engine.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        engine.onAuthorization = { [weak self] status in
            DispatchQueue.main.async { self?.authStatus = status }
        }
        engine.onLocation = { [weak self] location in
            DispatchQueue.main.async { self?.handle(location) }
        }

        audio.onLog = { [weak self] message in
            self?.appendLog(message)
        }

        // 接收端：收到一帧就交给注入器
        receiver.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        receiver.onFrame = { [weak self] frame, sid in
            DispatchQueue.main.async {
                guard let self else { return }
                self.rxCount += 1
                self.lat = frame.lat
                self.lon = frame.lon
                self.accuracy = frame.accuracy
                self.altitude = frame.altitude
                self.speed = frame.speed
                self.bearing = frame.bearing
                self.fixCount += 1
                self.lastFixDate = Date()
                self.lastBaseAgeMs = frame.srcAgeMs
                self.fixAgeMs = frame.srcAgeMs
                self.online = true
                if !sid.isEmpty { self.lastRemoteSid = sid }
                // 注入器自己会做频率限制，这里直接转
                self.injector.update(latitude: frame.lat, longitude: frame.lon)
            }
        }

        injector.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        // 注入器的状态要反映到界面
        injector.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)

        // 隧道状态（连接中 / 已连接 / 失败）也要显示出来
        injector.tunnel.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)
    }

    // MARK: - 控制

    func start() {
        guard !running else { return }

        let room = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSid = room.isEmpty ? LinkProtocol.defaultSid : room
        if room.isEmpty { sid = finalSid }

        if role == .sender {
            // 发送端：局域网需要先校验地址；蓝牙走自动发现，不要求填 IP
            if mode == .wifi {
                let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !address.isEmpty else {
                    appendLog("请先填写接收端 IP，或切换到蓝牙模式")
                    return
                }
                guard (1...65535).contains(port) else {
                    appendLog("端口不合法：\(port)")
                    return
                }
            }
        } else {
            // 接收端：必须先有配对记录，否则注入无从谈起
            guard injector.hasRecord else {
                appendLog("接收端需要先导入配对文件，见下方「定位注入」")
                return
            }
            guard (1...65535).contains(port) else {
                appendLog("端口不合法：\(port)")
                return
            }
        }

        running = true
        online = false
        txCount = 0
        rxCount = 0
        fixCount = 0
        rttMs = -1
        rateHz = 0
        lastRateCount = 0
        lastRemoteSid = ""

        if role == .sender {
            guard openLink(sid: finalSid) else {
                running = false
                return
            }
            engine.start()
            // 定位是事件驱动的，靠心跳把最后一帧按 1Hz 续发，避免接收端判静默
            startHeartbeat()
            if keepAudioOn { audio.start() }
            appendLog("开始共享定位 · \(mode.title)")
        } else {
            receiver.start(mode: receiverMode, port: port, sid: finalSid)
            injector.start()
            appendLog("开始接收 · \(receiverMode.title)")
        }

        startRefreshTimer()
    }

    /// 接收端复用同一套链路枚举，但语义是「在哪个通道上等发送端」
    var receiverMode: LinkReceiver.Mode {
        mode == .ble ? .ble : .udp
    }

    /// 按当前链路打开通道。局域网失败要回滚，蓝牙是异步连，启动即视为成功。
    private func openLink(sid: String) -> Bool {
        switch mode {
        case .wifi:
            let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            return link.start(host: address, port: port, sid: sid, localPort: localPort)
        case .ble:
            ble.start(sid: sid)
            return true
        }
    }

    private func closeLink() {
        link.stop()
        ble.stop()
    }

    /// 运行中切换链路：关掉旧的，开新的，定位不停
    private func restartLink() {
        let room = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSid = room.isEmpty ? LinkProtocol.defaultSid : room

        online = false
        rttMs = -1
        appendLog("切换链路 → \(mode.title)")

        if role == .sender {
            closeLink()
            if !openLink(sid: finalSid) {
                appendLog("链路切换失败，已停止共享")
                stop()
            }
        } else {
            // 接收端换通道要连监听一起重建，但注入会话可以保留
            receiver.start(mode: receiverMode, port: port, sid: finalSid)
        }
    }

    func stop() {
        guard running else { return }
        running = false

        if role == .sender {
            // 先停定位，避免停止过程中还有新帧进入发送队列
            engine.stop()
            stopHeartbeat()
            closeLink()
            audio.stop()
        } else {
            receiver.stop()
            injector.stop()
        }

        refreshTimer?.invalidate()
        refreshTimer = nil

        online = false
        rateHz = 0
        appendLog("已停止")
    }

    func toggle() {
        if running {
            stop()
        } else {
            start()
        }
    }

    /// 供外部（如前后台切换）写入一条日志
    func note(_ text: String) {
        appendLog(text)
    }

    func requestAlwaysAuthorization() {
        engine.requestAlwaysUpgrade()
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - 定位回调

    private func handle(_ location: CLLocation) {
        guard running else { return }

        let frame = LocationFrame(location: location)
        lat = frame.lat
        lon = frame.lon
        accuracy = frame.accuracy
        altitude = frame.altitude
        speed = frame.speed
        bearing = frame.bearing
        fixCount += 1

        lastFixDate = Date()
        lastBaseAgeMs = frame.srcAgeMs
        fixAgeMs = frame.srcAgeMs

        // 缓存下来，供心跳定时器在没有新回调时续发
        lastFrame = frame
        lastFrameAt = Date()

        transmit(frame)
    }

    /// 把一帧发出去。链路选择在这里统一处理，心跳与实时帧共用。
    private func transmit(_ frame: LocationFrame) {
        let sent: Bool
        switch mode {
        case .wifi:
            sent = link.send(frame)
        case .ble:
            sent = ble.send(frame)
        }
        if sent {
            txCount += 1
        }
    }

    /// 固定 1Hz 的发送节奏。
    ///
    /// CoreLocation 只在坐标变化时回调，车停着、进隧道、信号弱时可能长时间没有新帧，
    /// 接收端就会判定链路静默。这里补两件事：
    ///  1. 距上次发送超过 1 秒，就用最后一帧续发，保证接收端始终有新帧；
    ///  2. 续发时把 `srcAgeMs` 按流逝时间推老，让接收端知道这是旧位置。
    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.heartbeatTick()
        }
        // .common 模式：滚动界面时也不停
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func heartbeatTick() {
        guard running, role == .sender, let frame = lastFrame else { return }
        let elapsed = Date().timeIntervalSince(lastFrameAt ?? Date())
        // 刚收到新帧就发过了，不重复
        guard elapsed >= 0.95 else { return }
        transmit(frame.aged(by: Int64(elapsed * 1000)))
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        lastFrame = nil
        lastFrameAt = nil
    }

    // MARK: - 每秒刷新派生指标

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func refresh() {
        guard running else { return }

        rateHz = fixCount - lastRateCount
        lastRateCount = fixCount

        if let last = lastFixDate {
            let elapsed = Int64(Date().timeIntervalSince(last) * 1000)
            fixAgeMs = lastBaseAgeMs + elapsed
        }
    }

    // MARK: - 日志

    private func appendLog(_ text: String) {
        DispatchQueue.main.async {
            self.logs.append(LogEntry(time: Date(), text: text))
            if self.logs.count > 120 {
                self.logs.removeFirst(self.logs.count - 120)
            }
        }
    }

    // MARK: - 展示辅助

    var statusText: String {
        if !running { return "未启动" }
        if role == .receiver {
            if online { return "接收中" }
            return receiverMode == .ble ? "等待蓝牙" : "等待发送端"
        }
        if online { return "已连接" }
        return mode == .ble ? "等待蓝牙" : "等待接收端"
    }

    /// 链路目标描述，显示在指标区上方
    var targetText: String {
        if role == .receiver {
            switch receiverMode {
            case .udp:
                return "监听 UDP \(port) · 房间码 \(sid)"
            case .ble:
                return receiver.bleAdvertising
                    ? "蓝牙广播中 · \(receiver.peerName.isEmpty ? "等待连接" : receiver.peerName)"
                    : "蓝牙未广播"
            }
        }
        switch mode {
        case .wifi:
            let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            return address.isEmpty ? "未填写接收端" : "\(address):\(port)"
        case .ble:
            if ble.connected { return "\(ble.peerName) · \(ble.mtu) 字节/包" }
            return ble.selectedName.isEmpty ? "未连接蓝牙设备" : ble.selectedName
        }
    }

    var coordinateText: String {
        guard fixCount > 0 else { return "--.-------, ---.-------" }
        return String(format: "%.7f, %.7f", lat, lon)
    }

    var authText: String {
        switch authStatus {
        case .notDetermined: return "未请求"
        case .restricted: return "被限制"
        case .denied: return "已拒绝"
        case .authorizedWhenInUse: return "使用期间"
        case .authorizedAlways: return "始终允许"
        @unknown default: return "未知"
        }
    }

    var needsAlwaysUpgrade: Bool {
        authStatus == .authorizedWhenInUse
    }
}
