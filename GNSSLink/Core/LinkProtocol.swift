import Foundation

/// 与 gnss-link Android 端完全一致的局域网协议常量。
///
/// 报文是单包 JSON（UTF-8），小于 1400 字节，不拆包不重传：
/// 定位是「最新值有效」的流，丢一帧无所谓，重传只会增加延迟。
enum LinkProtocol {

    static let version = 1

    /// 接收端 UDP 监听端口
    static let defaultPort = 7007

    /// 本机绑定端口：接收端会把 ACK / BEAT 回发到发送源的端口，固定端口便于排查与端口映射
    static let defaultLocalPort = 7008

    static let defaultSid = "8888"

    /// 单包上限，避免超过局域网 MTU 被分片
    static let maxPacket = 1400

    static let tLoc = "LOC"
    static let tAck = "ACK"
    static let tBeat = "BEAT"
    static let tWho = "WHO"
    static let tHere = "HERE"
    static let tBye = "BYE"
}
