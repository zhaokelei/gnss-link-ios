import Foundation

/// 传输方式。两条链路并存：局域网 UDP 为主，蓝牙 BLE 用于没有同一个 Wi-Fi 的场景。
enum LinkMode: String, CaseIterable, Identifiable {
    case wifi
    case ble

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wifi: return "局域网"
        case .ble: return "蓝牙"
        }
    }

    var subtitle: String {
        switch self {
        case .wifi: return "同一个 Wi-Fi，延迟更低"
        case .ble: return "不用同一个网络，稍慢一些"
        }
    }

    var symbol: String {
        switch self {
        case .wifi: return "wifi"
        case .ble: return "antenna.radiowaves.left.and.right"
        }
    }
}
