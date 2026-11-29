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

/// 角色：发送端采集本机 GPS 发出去，接收端收别人的坐标注入系统定位。
///
/// 接收端依赖「开发者定位模拟通道」，需要开发者模式 + 配对记录 + 回环隧道，
/// 三者缺一不可。具体见 docs/injection.md。
enum AppRole: String, CaseIterable, Identifiable {
    case sender
    case receiver

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sender: return "发送"
        case .receiver: return "接收"
        }
    }

    var symbol: String {
        switch self {
        case .sender: return "location.fill"
        case .receiver: return "location.fill.viewfinder"
        }
    }

    var summary: String {
        switch self {
        case .sender: return "把本机 GPS 发给另一台设备"
        case .receiver: return "收别人的坐标，注入本机定位"
        }
    }
}
