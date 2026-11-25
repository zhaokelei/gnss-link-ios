import CoreLocation
import Foundation

/// CoreLocation 封装：负责权限、持续定位与后台会话。
///
/// iOS 的后台策略和 Android 完全不同：没有 START_STICKY，进程被杀不会自动重启。
/// 能做的是把系统允许的三件事都做到位：
///  1. Info.plist 声明 UIBackgroundModes = location
///  2. allowsBackgroundLocationUpdates = true（系统会保活进程）
///  3. iOS 17+ 再叠加 CLBackgroundActivitySession（前台 when-in-use 授权也能后台续跑）
final class LocationEngine: NSObject, CLLocationManagerDelegate {

    var onLocation: ((CLLocation) -> Void)?
    var onAuthorization: ((CLAuthorizationStatus) -> Void)?
    var onLog: ((String) -> Void)?

    private let manager = CLLocationManager()

    /// iOS 17+ 的后台活动会话。用 Any 存，避免可用性标注污染整个类
    private var backgroundSession: Any?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        // 静止时不要自动暂停，否则车停一会儿链路就断了
        manager.pausesLocationUpdatesAutomatically = false
        // 千万不要用 .automotiveNavigation：那会把坐标吸附到道路上，
        // 原样转发给接收端后，辅路会被拉到主路。
        manager.activityType = .otherNavigation
        manager.showsBackgroundLocationIndicator = true
        manager.allowsBackgroundLocationUpdates = true
    }

    func start() {
        let status = manager.authorizationStatus
        onAuthorization?(status)

        if status == .notDetermined {
            // 直接要「始终允许」：后台续跑是本功能的核心需求
            manager.requestAlwaysAuthorization()
        }
        if status == .denied || status == .restricted {
            onLog?("定位权限被拒绝，请到 设置 → 隐私与安全性 → 定位服务 中允许")
            return
        }

        if #available(iOS 17.0, *) {
            if backgroundSession == nil {
                backgroundSession = CLBackgroundActivitySession()
            }
        }

        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
        if #available(iOS 17.0, *),
           let session = backgroundSession as? CLBackgroundActivitySession {
            session.invalidate()
        }
        backgroundSession = nil
    }

    /// 权限被用户改成「使用期间」后，用这个再催一次「始终允许」
    func requestAlwaysUpgrade() {
        manager.requestAlwaysAuthorization()
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        onAuthorization?(status)
        if status == .authorizedAlways || status == .authorizedWhenInUse {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        // horizontalAccuracy 为负表示这次定位无效（冷启动或信号丢失）
        guard location.horizontalAccuracy >= 0 else { return }
        onLocation?(location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        onLog?("定位失败：\(error.localizedDescription)")
    }
}
