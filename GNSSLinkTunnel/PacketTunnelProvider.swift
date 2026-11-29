import Foundation
import NetworkExtension

/// 本机设备通道。
///
/// 它的作用只有一个：让主 App 能访问到 iPhone 自己的系统服务
/// （`com.apple.dt.simulatelocation`，苹果给 Xcode 调试用的定位模拟服务）。
///
/// 为什么不能直连 127.0.0.1：`remotepairingd` 处理回环连接时状态机会死锁，
/// 必须手动关掉再打开开发者模式才能恢复。所以要让连接「看起来来自外部网卡」。
///
/// 做法是把发往 `10.7.0.1` 的 IP 包捕获后交换源/目标地址再写回去，等于把包
/// 反射回本机协议栈。对 `remotepairingd` 来说，这就像局域网里另一台设备连进来。
///
/// 注意：这不是代理，不解密 HTTPS、不装 CA、不改变公网出口，只处理这一个地址。
final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var isRunning = false

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let configuredAddress = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration?["localAddress"] as? String ?? "10.7.0.2/30"

        guard let (address, mask) = Self.parseLocalAddress(configuredAddress) else {
            completionHandler(NSError(
                domain: "GNSSLinkTunnelConfiguration",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "本机地址格式无效：\(configuredAddress)"]
            ))
            return
        }

        let ipv4 = NEIPv4Settings(addresses: [address], subnetMasks: [mask])
        // 只接管发往对端的包，其它流量一概不碰
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Self.peerAddress,
                                           subnetMask: "255.255.255.255")]

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.peerAddress)
        settings.ipv4Settings = ipv4

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard error == nil else {
                completionHandler(error)
                return
            }
            self?.isRunning = true
            self?.reflectPackets()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        isRunning = false
        completionHandler()
    }

    /// 交换 IPv4 源/目标地址后原样写回。
    ///
    /// 只改地址，不动载荷：上层是加密的开发者会话，改一个字节都会校验失败。
    private func reflectPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.isRunning else { return }

            var reflected: [Data] = []
            var reflectedProtocols: [NSNumber] = []

            for index in packets.indices
            where protocols.indices.contains(index) && protocols[index].int32Value == AF_INET {

                guard packets[index].count >= 20,
                      packets[index][0] >> 4 == 4,
                      Int(packets[index][0] & 0x0F) * 4 <= packets[index].count else { continue }

                var packet = packets[index]
                packet.withUnsafeMutableBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    let header = base.assumingMemoryBound(to: UInt8.self)
                    // IPv4 头里源地址在 12..15，目标地址在 16..19
                    for offset in 0..<4 {
                        let oldSource = header[12 + offset]
                        header[12 + offset] = header[16 + offset]
                        header[16 + offset] = oldSource
                    }
                }
                reflected.append(packet)
                reflectedProtocols.append(protocols[index])
            }

            if !reflected.isEmpty {
                self.packetFlow.writePackets(reflected, withProtocols: reflectedProtocols)
            }
            self.reflectPackets()
        }
    }

    /// 对端地址固定，配对连接依赖这个值
    private static let peerAddress = "10.7.0.1"

    /// 校验并拆出 `地址/前缀`。拒绝 127.x 与本机回环，避免误配把设备搞死锁。
    private static func parseLocalAddress(_ value: String) -> (String, String)? {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]), (1...32).contains(prefix) else {
            return nil
        }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        let numbers = octets.compactMap { Int($0) }
        guard numbers.count == 4,
              numbers.allSatisfy({ (0...255).contains($0) }),
              (1...223).contains(numbers[0]),
              numbers[0] != 127,
              numbers != [10, 7, 0, 1] else { return nil }

        let address = numbers.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let mask = UInt32.max << (32 - prefix)
        if prefix < 31 && (address & ~mask == 0 || address & ~mask == ~mask) { return nil }

        let maskText = [24, 16, 8, 0].map { String((mask >> $0) & 0xff) }.joined(separator: ".")
        return (numbers.map(String.init).joined(separator: "."), maskText)
    }
}
