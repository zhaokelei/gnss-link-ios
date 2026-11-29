import CoreLocation
import Foundation

/// 一帧可跨设备传输的定位数据。
///
/// 坐标系与 Android 端保持一致：全部使用 WGS-84 原始坐标，绝不转 GCJ-02。
/// 接收端注入 test provider 后，高德 / 腾讯 / 百度地图会按各自规则再做偏移；
/// 如果这里先转成 GCJ-02 再灌进去，地图上会稳定偏移 300~700 米。
struct LocationFrame {

    let lat: Double
    let lon: Double
    let altitude: Double
    let accuracy: Double
    let speed: Double
    let bearing: Double
    let verticalAccuracy: Double
    let speedAccuracy: Double
    let bearingAccuracy: Double
    let timeMs: Int64
    /// 这一帧生成时，GPS 源点已经「老」了多少毫秒。
    /// 接收端用它加本地流逝时间算源点年龄，因此两端不需要时钟同步。
    let srcAgeMs: Int64

    /// 接收端用：直接按字段构造，字段来自收到的 JSON
    init(lat: Double, lon: Double, altitude: Double, accuracy: Double,
         speed: Double, bearing: Double, verticalAccuracy: Double,
         speedAccuracy: Double, bearingAccuracy: Double,
         timeMs: Int64, srcAgeMs: Int64) {
        self.lat = lat
        self.lon = lon
        self.altitude = altitude
        self.accuracy = accuracy
        self.speed = speed
        self.bearing = bearing
        self.verticalAccuracy = verticalAccuracy
        self.speedAccuracy = speedAccuracy
        self.bearingAccuracy = bearingAccuracy
        self.timeMs = timeMs
        self.srcAgeMs = srcAgeMs
    }

    init(location: CLLocation) {
        // 保留 7 位小数 ≈ 1 厘米，足够且能压小 JSON
        func round(_ value: Double, _ digits: Int) -> Double {
            let factor = pow(10.0, Double(digits))
            return (value * factor).rounded() / factor
        }

        lat = round(location.coordinate.latitude, 7)
        lon = round(location.coordinate.longitude, 7)
        altitude = round(location.altitude, 2)
        accuracy = max(location.horizontalAccuracy, 1)
        // CoreLocation 用负值表示「无效」，直接透传会让接收端算出反向位移
        speed = location.speed >= 0 ? location.speed : 0
        bearing = location.course >= 0 ? location.course : 0
        verticalAccuracy = max(location.verticalAccuracy, 0)
        speedAccuracy = location.speedAccuracy >= 0 ? location.speedAccuracy : 0
        bearingAccuracy = location.courseAccuracy >= 0 ? location.courseAccuracy : 0
        timeMs = Int64(location.timestamp.timeIntervalSince1970 * 1000)

        let age = Date().timeIntervalSince(location.timestamp) * 1000
        srcAgeMs = min(max(Int64(age), 0), 60_000)
    }

    /// 没有新定位回调时，用最后一帧的坐标续发。
    ///
    /// 坐标原样保留，只把 `srcAgeMs` 按流逝时间推老：接收端据此能看出
    /// 「这是一个旧位置还在等新定位」，而不是误以为刚采到了新点。
    /// 保留原 `timeMs`，因为那才是这组坐标的真实采集时刻。
    func aged(by elapsedMs: Int64) -> LocationFrame {
        LocationFrame(
            lat: lat,
            lon: lon,
            altitude: altitude,
            accuracy: accuracy,
            speed: speed,
            bearing: bearing,
            verticalAccuracy: verticalAccuracy,
            speedAccuracy: speedAccuracy,
            bearingAccuracy: bearingAccuracy,
            timeMs: timeMs,
            srcAgeMs: min(srcAgeMs + max(elapsedMs, 0), 60_000)
        )
    }

    /// 编码成与 Android 端 `LocationFrame.toJson` 字段一一对应的 JSON
    func jsonData(sid: String, seq: Int64) -> Data? {
        let object: [String: Any] = [
            "v": LinkProtocol.version,
            "t": LinkProtocol.tLoc,
            "sid": sid,
            "seq": seq,
            "lat": lat,
            "lon": lon,
            "alt": altitude,
            "acc": accuracy,
            "spd": speed,
            "brg": bearing,
            "vacc": verticalAccuracy,
            "sacc": speedAccuracy,
            "bacc": bearingAccuracy,
            "tms": timeMs,
            "age": srcAgeMs
        ]
        return try? JSONSerialization.data(withJSONObject: object, options: [])
    }
}
