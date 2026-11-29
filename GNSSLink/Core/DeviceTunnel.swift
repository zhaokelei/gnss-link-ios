import Foundation
import NetworkExtension
import Combine

/// 内置设备隧道的开关。
///
/// 主 App 不直接处理 IP 包，只负责让系统把扩展跑起来：
/// 建配置 → 保存 → `startVPNTunnel()`。真正的包反射在 `GNSSLinkTunnel` 里。
///
/// 隧道只为一件事存在：让 App 能连到本机的 `com.apple.dt.simulatelocation`。
/// 它不是上网代理，连接期间公网出口不变。
///
/// 线程约定：所有 `@Published` 只在主线程写入（见 `setState`），
/// 异步方法返回后不直接改状态，避免与 SwiftUI 的更新时机冲突。
final class DeviceTunnel: ObservableObject {

    /// 扩展的 Bundle ID：主 App 加 `.tunnel`，与 project.yml 里保持一致
    static var providerBundleID: String {
        (Bundle.main.bundleIdentifier ?? "cn.iqiq.gnsslink") + ".tunnel"
    }

    /// 本机在虚拟网段上的地址。对端固定 10.7.0.1，这个值不能与之相同。
    static let defaultLocalAddress = "10.7.0.2/30"

    /// 隧道对端地址，配对连接写死用它
    static let peerAddress = "10.7.0.1"

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var lastError: String?
    @Published private(set) var isStarting = false

    /// 隧道是否真的可用。签名里没有 Packet Tunnel 权限时这里永远到不了 true。
    var isConnected: Bool { status == .connected }

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    /// 本次启动是为定位会话服务的，会话结束就自动断开
    private var startedForSession = false
    /// 用户手动开的隧道，不因会话结束而关掉
    private var keepRunning = false

    init() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else { return }
            // 通知已在主队列投递
            guard let self, connection === self.manager?.connection else { return }

            let current = connection.status
            self.setState(status: current)

            // 用户在系统设置里手动断开，就不再当作「会话期间保活」
            if current == .disconnected {
                self.keepRunning = false
                self.startedForSession = false
            }
            if self.isStarting, current == .disconnected {
                connection.fetchLastDisconnectError { error in
                    guard let error else { return }
                    DispatchQueue.main.async { self.report(error) }
                }
            }
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    // MARK: - 状态刷新

    /// 同步一次系统里的真实状态（用户可能在设置里手动改过）
    func refresh() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let matching = managers.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == Self.providerBundleID
            }
            let found = matching.first(where: \.isEnabled) ?? matching.first
            let current = found?.connection.status ?? .invalid
            await MainActor.run {
                self.manager = found
                self.status = current
            }
        } catch {
            await MainActor.run { self.report(error) }
        }
    }

    // MARK: - 启动

    /// 为一次定位会话启动隧道。会话结束调 `stopAfterSession()`。
    @discardableResult
    func startForSession() async -> Bool {
        let ok = await start()
        if ok {
            await MainActor.run {
                self.keepRunning = false
                self.startedForSession = true
            }
        }
        return ok
    }

    /// 启动隧道。已经连着就直接返回成功。
    @discardableResult
    func start() async -> Bool {
        let alreadyStarting = await MainActor.run { () -> Bool in
            if self.isStarting { return true }
            self.isStarting = true
            self.lastError = nil
            return false
        }
        if alreadyStarting { return false }

        await refresh()

        let currentStatus = await MainActor.run { self.status }
        if currentStatus == .connected {
            await MainActor.run { self.isStarting = false }
            return true
        }

        do {
            let existing = await MainActor.run { self.manager }
            let tunnel = existing ?? NETunnelProviderManager()
            let saved = tunnel.protocolConfiguration as? NETunnelProviderProtocol

            // 重签名或用户改过设置后，系统可能把配置禁用；显式启动即视为授权重新启用
            let needsSave = existing == nil
                || !tunnel.isEnabled
                || saved?.providerBundleIdentifier != Self.providerBundleID

            if needsSave {
                let configuration = NETunnelProviderProtocol()
                configuration.providerBundleIdentifier = Self.providerBundleID
                configuration.serverAddress = "GNSSLink 本机通道"
                configuration.providerConfiguration = ["localAddress": Self.defaultLocalAddress]
                tunnel.protocolConfiguration = configuration
                tunnel.localizedDescription = "GNSSLink 设备隧道"
                tunnel.isEnabled = true
                try await tunnel.saveToPreferences()
                try await tunnel.loadFromPreferences()
            }

            await MainActor.run { self.manager = tunnel }

            guard tunnel.isEnabled else {
                throw NSError(domain: NEVPNErrorDomain, code: 2)
            }

            try tunnel.connection.startVPNTunnel()

            // 启动是异步的，等它真的连上（最多 8 秒）
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                let state = tunnel.connection.status
                await MainActor.run { self.status = state }
                if state == .connected {
                    await MainActor.run { self.isStarting = false }
                    return true
                }
                let failed = await MainActor.run { self.lastError != nil }
                if state == .disconnected, failed {
                    await MainActor.run { self.isStarting = false }
                    return false
                }
            }

            await MainActor.run {
                self.lastError = "隧道启动超时。请确认签名时 App 与扩展都拿到了 Packet Tunnel 权限。"
                self.isStarting = false
            }
            return false
        } catch {
            await MainActor.run {
                self.report(error)
                self.isStarting = false
            }
            return false
        }
    }

    // MARK: - 停止

    /// 会话结束：只有「为会话而开」且用户没手动保活时才断
    func stopAfterSession() {
        guard startedForSession, !keepRunning else { return }
        startedForSession = false
        manager?.connection.stopVPNTunnel()
        setState(status: manager?.connection.status ?? .invalid)
    }

    /// 用户主动关闭
    func stop() {
        keepRunning = false
        startedForSession = false
        manager?.connection.stopVPNTunnel()
        setState(status: manager?.connection.status ?? .invalid)
    }

    // MARK: - 内部

    /// 只在主线程写状态
    private func setState(status: NEVPNStatus) {
        if Thread.isMainThread {
            self.status = status
        } else {
            DispatchQueue.main.async { self.status = status }
        }
    }

    // MARK: - 错误说明

    private func report(_ error: Error) {
        let actual = error as NSError
        if actual.domain == NEVPNErrorDomain {
            switch actual.code {
            case 1:
                lastError = "隧道配置无效。请到 设置 → 通用 → VPN 与设备管理 里检查是否允许了本 App。"
            case 2:
                lastError = "iOS 把这个 VPN 配置禁用了。请到 设置 → 通用 → VPN 与设备管理 → VPN 里启用 GNSSLink；若启用不了，说明签名时缺少 Packet Tunnel 权限。"
            case 4:
                lastError = "VPN 配置已变更，请退出本页重试。"
            case 5:
                lastError = "系统无法保存 VPN 配置。请确认 App 与扩展的签名描述文件都授予了 Packet Tunnel 权限。"
            default:
                lastError = "隧道启动失败（NEVPNError \(actual.code)）：\(actual.localizedDescription)"
            }
        } else {
            lastError = "隧道启动失败：\(actual.localizedDescription)"
        }
    }
}
