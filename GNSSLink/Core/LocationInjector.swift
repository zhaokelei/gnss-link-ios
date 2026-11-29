import Combine
import Foundation

/// 定位注入管理器：把「收到的一帧坐标」变成「系统定位」。
///
/// 这是接收端的核心。流程：
///   1. 有配对记录（钥匙串）；
///   2. 隧道连着，能发现本机配对服务；
///   3. 建立会话，首次写入坐标；
///   4. 之后每收到一帧就 update 一次，坐标持续跟随；
///   5. 停止时 cancel，Rust 侧发 clear 把定位恢复成真实位置。
///
/// 隧道走 App 内置的 `DeviceTunnel`，不依赖 LocalDevVPN 之类的外部 App。
/// 会话开始时自动拉起，停止并清除定位后自动断开。
///
/// 为什么不做定时外推：Android 端接收端会做 10Hz 外推让蓝点连续移动，
/// 但 iOS 这里每次写入都要过一条加密隧道，10Hz 会明显吃电。
/// 1Hz 的 LOC 帧直接透传，配合导航 App 自己的平滑已经够用。
final class LocationInjector: ObservableObject {

    enum Phase: Equatable {
        case idle                  // 未启动
        case discovering           // 正在找本机配对服务
        case connecting            // 找到了，正在建会话
        case injecting             // 注入中
        case failed(String)        // 失败，带原因

        var text: String {
            switch self {
            case .idle: return "未注入"
            case .discovering: return "正在连接设备…"
            case .connecting: return "正在建立会话…"
            case .injecting: return "注入中"
            case .failed(let reason): return reason
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var injectedCount = 0
    @Published private(set) var lastLatitude = 0.0
    @Published private(set) var lastLongitude = 0.0
    @Published private(set) var hasRecord = false

    var onLog: ((String) -> Void)?

    private let store = PairingRecordStore()
    private let discovery = PairingServiceDiscovery()
    private let bridge = WrapPinBridge()

    /// 内置设备隧道。会话开始时自动拉起，停止后自动断开。
    let tunnel = DeviceTunnel()

    /// iOS 27+ 的本机配对（六位码），不需要电脑
    let pairing = PairingCoordinator()

    private var record: Data?
    private var endpoint: PairingServiceDiscovery.Endpoint?
    private var wantsInjection = false
    private var lastUpdateAt: TimeInterval = 0
    private var retryWork: DispatchWorkItem?
    /// 本次会话是否由我们拉起了隧道，用于停止时决定要不要关
    private var startedTunnel = false

    /// 两次写入的最小间隔。1Hz 帧不会触发限流，异常高频时兜底。
    private let minimumInterval: TimeInterval = 0.15

    init() {
        hasRecord = store.hasRecord
        // 六位码配对成功后，把记录同步到注入器自己的缓存
        pairing.onLog = { [weak self] text in
            self?.log(text)
        }
        pairing.onPaired = { [weak self] in
            self?.reloadRecord()
        }
    }

    // MARK: - 配对记录

    /// 导入 RPPairing 文件。校验通过才落盘。
    func importRecord(from url: URL) throws -> PairingSummary {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        return try importRecord(data: data)
    }

    func importRecord(data: Data) throws -> PairingSummary {
        let summary = try WrapPinBridge.validatePairingRecord(data)
        try store.save(data)
        record = data
        hasRecord = true
        log("配对记录已导入 · \(summary.identifier) · \(summary.fingerprint)")
        return summary
    }

    func removeRecord() {
        store.remove()
        record = nil
        hasRecord = false
        stop()
        log("配对记录已删除")
    }

    /// 六位码配对成功后调用：从钥匙串重新读一遍，刷新状态。
    func reloadRecord() {
        let data = store.load()
        record = data
        hasRecord = data != nil
        if hasRecord {
            log("配对记录已就绪")
        }
    }

    // MARK: - 注入控制

    /// 开始注入。必须先有配对记录。
    func start() {
        guard !wantsInjection else { return }

        guard let data = record ?? store.load() else {
            phase = .failed("请先导入配对文件")
            log("注入中止：没有配对记录")
            return
        }
        record = data
        wantsInjection = true
        injectedCount = 0
        connect()
    }

    func stop() {
        wantsInjection = false
        retryWork?.cancel()
        retryWork = nil
        discovery.stop()
        bridge.cancel()
        if phase == .injecting || phase == .connecting || phase == .discovering {
            phase = .idle
        }
        // 等清除命令走完再断隧道，否则真实位置可能恢复不了
        if startedTunnel {
            startedTunnel = false
            let deviceTunnel = tunnel
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run { deviceTunnel.stopAfterSession() }
            }
        }
        log("已停止注入，定位恢复为真实位置")
    }

    /// 收到一帧就调用。会话没就绪时静默丢弃，不排队——
    /// 定位是「最新值有效」，补发旧帧只会让蓝点滞后。
    func update(latitude: Double, longitude: Double) {
        guard wantsInjection, phase == .injecting else { return }

        let now = Date().timeIntervalSince1970
        guard now - lastUpdateAt >= minimumInterval else { return }
        lastUpdateAt = now

        lastLatitude = latitude
        lastLongitude = longitude

        if bridge.update(latitude: latitude, longitude: longitude) {
            injectedCount += 1
        }
    }

    // MARK: - 连接流程

    private func connect() {
        phase = .discovering
        log("正在准备本机通道…")

        // 先确保内置隧道连上，否则发现不到配对服务
        Task { [weak self] in
            guard let self, self.wantsInjection else { return }

            if !self.tunnel.isConnected {
                self.log("正在启动内置隧道…")
                let ok = await self.tunnel.startForSession()
                guard self.wantsInjection else { return }
                if !ok {
                    let reason = self.tunnel.lastError ?? "隧道启动失败"
                    DispatchQueue.main.async {
                        self.phase = .failed(reason)
                        self.log("隧道启动失败：\(reason)")
                        self.scheduleRetry()
                    }
                    return
                }
                self.startedTunnel = true
                self.log("隧道已连接")
            }
            DispatchQueue.main.async { self.discoverService() }
        }
    }

    /// 隧道就绪后找本机配对服务
    private func discoverService() {
        guard wantsInjection else { return }
        phase = .discovering
        log("正在发现本机配对服务…")

        discovery.discover { [weak self] result in
            guard let self, self.wantsInjection else { return }

            switch result {
            case .success(let endpoint):
                self.endpoint = endpoint
                self.openSession(endpoint)

            case .failure(let error):
                self.phase = .failed(error.localizedDescription)
                self.log("发现失败：\(error.localizedDescription)")
                self.scheduleRetry()
            }
        }
    }

    private func openSession(_ endpoint: PairingServiceDiscovery.Endpoint) {
        guard let record else {
            phase = .failed("配对记录丢失")
            return
        }

        phase = .connecting
        log("已发现服务 \(endpoint.host):\(endpoint.port)，正在建立会话…")

        // 初始坐标用上一次收到的，没有就用 0（首帧到来会立刻覆盖）
        bridge.startSession(
            record: record,
            peerAddress: endpoint.host,
            port: endpoint.port,
            serviceIdentifier: endpoint.identifier,
            authTag: endpoint.authTag,
            latitude: lastLatitude,
            longitude: lastLongitude,
            onStarted: { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.wantsInjection else { return }
                    self.phase = .injecting
                    self.log("注入已就绪，坐标开始跟随")
                }
            },
            onFinished: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch result {
                    case .success:
                        if self.phase == .injecting { self.phase = .idle }
                    case .failure(let error):
                        // 主动停止触发的 cancel 不算错误
                        guard self.wantsInjection else { return }
                        self.phase = .failed(error.localizedDescription)
                        self.log("注入中断：\(error.localizedDescription)")
                        self.scheduleRetry()
                    }
                }
            }
        )
    }

    /// 失败后 5 秒重试。隧道可能刚连上，或者用户刚打开 VPN。
    private func scheduleRetry() {
        retryWork?.cancel()
        guard wantsInjection else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantsInjection else { return }
            self.log("重试连接…")
            self.connect()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func log(_ text: String) {
        onLog?(text)
    }

    deinit {
        retryWork?.cancel()
        discovery.stop()
        bridge.cancel()
    }
}
